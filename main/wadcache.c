/* Optional USB OTG IWAD cache. The core confines cache_* to /SYSTEM/CACHE/DOOM/.
 * Only the game task owns handles or performs I/O. The command task just
 * acknowledges the SPG and publishes work. SPDX-License-Identifier: GPL-2.0-or-later */
#include "vd_port.h"
#include "vd_wadcache.h"
#include <string.h>

/* 77/F7, launcher/wadcache.asm. No copy is scheduled by a probe or a poll. */
enum { SD=0, CHECK=1, ASK=2, HIT=3, FAILED=4, COPY=5 };
/* Внутренний итог одной попытки установки: флешка отказала — попробовать файл заново. */
enum { RETRY=100 };
/* Блок установки: 8 КБ = 16 секторов = два буфера драйвера флешки по 4 КБ. Запись идёт ровными
 * блоками с границы 8 КБ: флешке не приходится дописывать начатый сектор отдельной передачей
 * (с прежними кусками по 4064 байта на каждый кусок выходило две записи, одна — в один сектор). */
#define BLOCK 8192u
/* Сколько раз пробовать записать один WAD. На плате 27.12.2026 при установке DOOM2.WAD флешка
 * 10 секунд не отвечала на запись (в журнале два «Transfer failed: Status 3» подряд — драйвер
 * USB ждёт передачу 5 секунд), и установка просто кончалась отказом. */
#define INSTALL_TRIES 3
static unsigned state, percent;
static void *usb;
/* One slot per canonical IWAD. Only the worker touches an open file.
 * The SPG sends the final menu choice separately, with command 70. */
static const char *const names[]={"DOOM.WAD","DOOM1.WAD","DOOM2.WAD"};
static struct { uint32_t size; unsigned result; } files[3];
static unsigned current;

void vd_usb_reset(void) {
    state=SD; percent=0; usb=NULL; current=0;
    memset(files,0,sizeof(files));
}

static int supported(void) {
    return vd_core->size>=offsetof(zm_core_t,cache_close)+sizeof(vd_core->cache_close)
        && vd_core->cache_ready && vd_core->cache_open && vd_core->cache_read
        && vd_core->cache_write && vd_core->cache_close;
}

static int parse_file(const uint8_t *p,unsigned n,uint32_t *size) {
    if(n<6 || n>17 || p[n-1])return -1;
    *size=(uint32_t)p[0] | (uint32_t)p[1]<<8 | (uint32_t)p[2]<<16 | (uint32_t)p[3]<<24;
    if(*size<12)return -1;
    for(unsigned i=0;i<3;i++)
        if(strlen(names[i])==n-5 && !memcmp(p+4,names[i],n-4))return (int)i;
    return -1;
}

int vd_usb_select(const uint8_t *p,unsigned n) {
    unsigned s=__atomic_load_n(&state,__ATOMIC_ACQUIRE);
    if(s==CHECK || s==COPY)return 0;
    uint32_t size;
    int slot=parse_file(p,n,&size);
    if(slot<0)return 0;
    current=(unsigned)slot;
    vd_wad_size=size;
    strcpy(vd_wad_name,names[current]);
    return 1;
}

int vd_usb_command(const uint8_t *p,unsigned length) {
    unsigned s=__atomic_load_n(&state,__ATOMIC_ACQUIRE);
    if(!length || s==CHECK || s==COPY) {
        uint8_t status[2]={(uint8_t)s,(uint8_t)__atomic_load_n(&percent,__ATOMIC_RELAXED)};
        vd_core->reply(0xF7,status,sizeof(status));
        return 0;
    }
    /* 1.3: "W?" or "WY" followed by size/name. Accept 1.2 single-file
     * probes and its one-byte Y too. Never install an unprobed file. */
    int tagged=length>=15 && p[0]=='W' && (p[1]=='?' || p[1]=='Y');
    int copy=tagged?p[1]=='Y':length==1 && p[0]=='Y';
    uint32_t size=files[current].size;
    int slot=tagged?parse_file(p+2,length-2,&size):parse_file(p,length,&size);
    if(length==1 && copy)slot=(int)current;
    unsigned next=FAILED;
    if(slot>=0 && (!copy || (files[slot].result==ASK && files[slot].size==size))) {
        next=supported() && vd_core->cache_ready()?(copy?COPY:CHECK):SD;
    }
    uint8_t status[2]={(uint8_t)next,0};
    if(vd_core->reply(0xF7,status,sizeof(status))!=ZM_OK)return 0;
    if(next==CHECK || next==COPY) {
        current=(unsigned)slot;
        files[current].size=size;
        files[current].result=SD;
    }
    __atomic_store_n(&percent,0,__ATOMIC_RELAXED);
    __atomic_store_n(&state,next,__ATOMIC_RELEASE);
    return next==CHECK || next==COPY;
}

void vd_usb_close(void) {
    if(usb)vd_core->cache_close(usb,0);   /* also discard an interrupted writer */
    usb=NULL;
}
int vd_usb_active(void) { return usb!=NULL; }

int vd_usb_read(uint32_t offset,void *out,uint32_t length) {
    if(!usb)return 0;
    uint32_t got=0;
    if(vd_core->cache_read(usb,offset,out,length,&got)==ZM_OK && got==length)return 1;
    vd_usb_close();
    vd_core->log("doom: USB read failed at %u, switching to Evo SD",(unsigned)offset);
    return 0;                           /* caller refills the entire block from SD */
}

static int open_copy(const char *name,uint32_t expected) {
    uint32_t size=0;
    int result=vd_core->cache_open(name,ZM_CACHE_READ,&usb,&size);
    if(result!=ZM_OK || !usb)return result==ZM_NOT_FOUND?ASK:FAILED;
    if(size==expected)return HIT;
    vd_usb_close();
    return ASK;
}
void vd_usb_start(void) {
    if(files[current].result==HIT && files[current].size==vd_wad_size)
        open_copy(vd_wad_name,vd_wad_size);
}

/* Accept a raw WAD copied by hand too. Check the header, middle and tail
 * (usually the lump directory) against SD without re-reading megabytes. */
static int probe(uint8_t *scratch,const char *name,uint32_t length) {
    int s=open_copy(name,length);
    if(s!=HIT)return s;
    uint32_t count=length<512?length:512;
    uint32_t last=length-count;
    const uint32_t at[]={0,last/2,last};
    for(unsigned i=0;i<3;i++) {
        if(i && at[i]==at[i-1])continue;
        if(!vd_usb_read(at[i],scratch,count))return FAILED;
        if(vd_sd_read(at[i],scratch+512,count)!=count) {
            vd_usb_close();return FAILED;
        }
        if(memcmp(scratch,scratch+512,count)) {
            vd_usb_close();return ASK;
        }
    }
    return HIT;
}

/* Одна попытка записать WAD на флешку. Итог: HIT — записан и открыт для чтения; FAILED — отказала
 * карта Evo или файл не IWAD (повтор не поможет); RETRY — отказала флешка.
 * Конвейер: пока прошлый блок пишется на флешку, программа Z80 уже читает с карты следующий —
 * просьба о нём уходит до записи (vd_sd_begin), ответ забирается после (vd_sd_end). Так время
 * чтения карты и время записи флешки не складываются. Опережение — только когда загрузчик шлёт
 * порции DMA: кадрами блок 8 КБ — это девять просьб, их ведёт vd_sd_read.
 * sd_ms и usb_ms — сколько времени ушло на ожидание карты и на запись (для журнала). */
static int install_once(uint8_t *block,const char *name,uint32_t length,uint32_t *sd_ms,uint32_t *usb_ms) {
    uint32_t size=0;
    if(vd_core->cache_open(name,ZM_CACHE_WRITE,&usb,&size)!=ZM_OK || !usb)return RETRY;
    uint32_t at=0;
    int ahead=0;                        /* просьба о блоке со смещения at уже послана */
    while(at<length) {
        uint32_t n=length-at;
        if(n>BLOCK)n=BLOCK;
        uint32_t t=vd_core->millis();
        size_t got=0;
        if(ahead) { got=vd_sd_end(block,NULL); ahead=0; }
        /* без опережения либо опережающая просьба не удалась — обычным чтением, с его повторами */
        if(got!=n)got=vd_sd_read(at,block,n);
        *sd_ms+=vd_core->millis()-t;
        if(got!=n)goto failed;
        if(!at && memcmp(block,"IWAD",4))goto failed;
        uint32_t next=at+n;
        if(next<length && vd_sd_fast()) {
            uint32_t m=length-next;
            if(m>BLOCK)m=BLOCK;
            ahead=vd_sd_begin(next,m);
        }
        vd_checkpoint();
        t=vd_core->millis();
        int written=vd_core->cache_write(usb,block,n);
        *usb_ms+=vd_core->millis()-t;
        if(written!=ZM_OK) {
            if(ahead)vd_sd_cancel();
            vd_usb_close();
            return RETRY;
        }
        at=next;
        __atomic_store_n(&percent,(unsigned)((uint64_t)at*100/length),__ATOMIC_RELAXED);
    }
    vd_checkpoint();
    uint32_t t=vd_core->millis();
    int result=vd_core->cache_close(usb,1);
    usb=NULL;
    *usb_ms+=vd_core->millis()-t;
    if(result!=ZM_OK || open_copy(name,length)!=HIT) {
        vd_usb_close();
        return RETRY;
    }
    return HIT;
failed:
    vd_usb_close();
    return FAILED;
}

/* Установить WAD на флешку: до INSTALL_TRIES попыток. После отказа флешки файл пишется заново с
 * начала: дописать его нельзя (cache_open на запись всегда начинает файл заново), а недописанный
 * «имя.$$$» прошивка удаляет при cache_close без сохранения. */
static int install(uint8_t *block,const char *name,uint32_t length) {
    uint32_t started=vd_core->millis(),sd_ms=0,usb_ms=0;
    unsigned attempt=1;
    int result;
    for(;;) {
        result=install_once(block,name,length,&sd_ms,&usb_ms);
        if(result!=RETRY)break;
        vd_core->log("doom: USB write failed for %s, attempt %u of %u",name,attempt,(unsigned)INSTALL_TRIES);
        if(attempt==INSTALL_TRIES)break;
        attempt++;
        __atomic_store_n(&percent,0,__ATOMIC_RELAXED);
        /* Дать флешке прийти в себя: секунду — всегда, потом до пяти, пока прошивка её не увидит. */
        for(unsigned i=0;i<50;i++) {
            vd_checkpoint();
            vd_core->delay(100);
            if(i>=9 && vd_core->cache_ready())break;
        }
        if(!vd_core->cache_ready())break;
    }
    if(result==RETRY)result=FAILED;
    if(result==HIT)vd_core->log("doom: USB install %s: %u KB in %u s (Evo SD %u s, USB %u s), %s, attempts %u",
        name,(unsigned)(length/1024),(unsigned)((vd_core->millis()-started)/1000),(unsigned)(sd_ms/1000),
        (unsigned)(usb_ms/1000),vd_sd_fast()?"DMA":"frames",attempt);
    return result;
}

/* --- настройки на флешке ---------------------------------------------------------------------
 * DEFAULT.CFG и DOOM.CFG лежат на флешке рядом с WAD, если флешка есть (пользователь, 27.12.2026).
 * На карту Evo пишет программа Z80 через драйвер FAT32, и игра всё это время стоит; на флешку пишет
 * сам ESP. Нет флешки или файла на ней — настройки берутся с карты Evo, как раньше (compat.c).
 * Сохранения игры (.DSG) — всегда на карте: папка на флешке — кэш, её могут очистить.
 * Все вызовы — из задачи игры: она же читает WAD, и прошивка держит оба файла открытыми. */
int vd_usb_settings(void) { return supported() && vd_core->cache_ready(); }

/* Прочитать файл настроек целиком. Итог: 1 — *data (освободить vd_free) и *size; 0 — файла нет или
 * он не читается. */
int vd_usb_load(const char *name,uint8_t **data,uint32_t *size) {
    void *file=NULL;
    uint32_t length=0,got=0;
    if(!vd_usb_settings() || vd_core->cache_open(name,ZM_CACHE_READ,&file,&length)!=ZM_OK || !file)return 0;
    uint8_t *text=length && length<=65536?vd_malloc(length):NULL;
    int ok=text && vd_core->cache_read(file,0,text,length,&got)==ZM_OK && got==length;
    vd_core->cache_close(file,0);
    if(!ok) { if(text)vd_free(text); return 0; }
    *data=text;*size=length;
    return 1;
}

/* На флешке ровно эти байты? Прошивка не сообщает об ошибке записи, случившейся при закрытии файла
 * (последние килобайты уходят на флешку именно тогда), поэтому файл перечитывается. */
static int stored(const char *name,const uint8_t *data,uint32_t size) {
    uint8_t *text=NULL;
    uint32_t length=0;
    int same=vd_usb_load(name,&text,&length) && length==size && !memcmp(text,data,size);
    if(text)vd_free(text);
    return same;
}

/* Записать файл настроек. cache_open пишет во временный «имя.$$$», cache_close(…,1) ставит его на
 * место прежнего: обрыв записи прежние настройки не портит. Итог: 1 — на флешке новые настройки. */
int vd_usb_store(const char *name,const uint8_t *data,uint32_t size) {
    void *file=NULL;
    uint32_t length=0,started=vd_core->millis();
    if(!vd_usb_settings() || vd_core->cache_open(name,ZM_CACHE_WRITE,&file,&length)!=ZM_OK || !file)return 0;
    int ok=vd_core->cache_write(file,data,size)==ZM_OK;
    if(vd_core->cache_close(file,ok)!=ZM_OK)ok=0;
    ok=ok && stored(name,data,size);
    uint32_t took=vd_core->millis()-started;
    if(!ok)vd_core->log("doom: %s not written to USB, using Evo SD",name);
    else vd_core->log("doom: %s saved to USB in %u ms",name,(unsigned)took);
    return ok;
}

/* Убрать файл настроек с флешки: новые настройки ушли на карту Evo, и прежние с флешки не должны
 * победить их при следующем запуске. */
void vd_usb_forget(const char *name) {
    if(vd_usb_settings() && vd_core->size>=offsetof(zm_core_t,cache_remove)+sizeof(vd_core->cache_remove)
       && vd_core->cache_remove)vd_core->cache_remove(name);
}

void vd_usb_work(uint8_t *scratch) {
    unsigned s=__atomic_load_n(&state,__ATOMIC_ACQUIRE);
    if(s!=CHECK && s!=COPY)return;
    const char *name=names[current];
    uint32_t size=files[current].size;
    int result=s==CHECK?probe(scratch,name,size):install(scratch,name,size);
    vd_usb_close();
    if(result==ASK && !vd_core->cache_ready())result=SD;
    if(result==FAILED)vd_core->log("doom: USB cache failed for %s, using Evo SD",name);
    if(result==HIT)vd_core->log("doom: USB cache %s %s (%u bytes)",s==CHECK?"hit":"installed",name,(unsigned)size);
    files[current].result=result;
    __atomic_store_n(&state,(unsigned)result,__ATOMIC_RELEASE);
}
