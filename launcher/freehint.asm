; Свободное место на карте: ищем заранее, в фоне, пока игра загружается.
; SPDX-License-Identifier: GPL-2.0-or-later
;
; ЗАЧЕМ. Игра пишет сохранения (а без флешки в ESP — и настройки) в новый файл TEMP, а потом
; переименовывает его: так прежний файл цел, даже если запись оборвалась. Новому файлу нужен
; свободный кластер. Какие кластеры заняты, записано в таблице FAT: по 4 байта на кластер, ноль —
; свободен. Драйвер FAT32 ищет ноль с запомненного места («подсказки»), а если оно занято — с
; последней шестнадцатой части карты. Когда там всё занято, он перебирает сектор за сектором, и
; дважды на одну запись. Игра посреди меню замирала дольше 10 секунд, и DOOM.ELF 1.4 останавливался
; («EVO FILE OPERATION TIMEOUT», плата, 27.12.2026).
;
; КАК ТЕПЕРЬ. Ищем свободное место сами и отдаём драйверу как подсказку — дальше он находит кластер
; сразу. Поиск долгий: на карте автора 1.4.1 искала 15 секунд, и всё это время запуск стоял. Поэтому
; теперь он идёт по одному сектору за проход главного цикла (Run, doom.asm): игра в это время
; загружается, клавиши и куски WAD обслуживаются как обычно. Запись, пришедшая раньше, чем поиск
; кончился, выполняется сразу — тогда место ищет сам драйвер, а DOOM.ELF ждёт до минуты.

FREE_HINT       equ #389A               ; WDOS.FSTFRC: откуда драйвер ищет свободный кластер (32 бита);
                                        ; закреплённая рабочая страница драйвера, как #389E рядом
FH_LOADING      equ 15                  ; шаг поиска — раз в 16 проходов Run, пока игра загружается,
FH_PLAYING      equ 63                  ; и раз в 64 прохода, когда идёт игра: чтение сектора карты —
                                        ; несколько мс, а клавиши опрашиваются раз в 256 проходов

; Начать поиск (перед главным циклом). Отказ карты — поиска не будет, подсказка прежняя.
; Портит все регистры и буфер сектора ScanBuffer.
FhStart:
        xor a
        ld (FhActive),a
        ld (FastCacheValid),a           ; буфер сектора сейчас станет другим
        ld (FhFound),a
        ld a,FH_LOADING
        ld (FhMask),a
        call ScanGeometry               ; начало FAT — в ScanFatStart, BPB тома — в ScanBuffer
        ret nz
        ; Сколько свободных кластеров в одном секторе FAT считать местом: на 64 КБ, больше игра за раз
        ; не пишет. Секторов в кластере 64 (карта 32 ГБ) — два кластера, 8 — шестнадцать.
        ld a,(ScanSectorsPerCluster)
        ld b,a
        ld a,128
.want:
        srl b
        jr z,.wanted
        rrca
        jr .want
.wanted:
        ld (FhWant),a
        ; Секторов в FAT — BPB +36 (32 бита). Последний не смотрим: в нём бывают записи за концом
        ; тома. Больше 65535 секторов (карта с 8 млн кластеров) — смотрим первые 65535.
        ld hl,(ScanBuffer+36)
        ld de,(ScanBuffer+38)
        ld a,d
        or e
        jr z,.size
        ld hl,#FFFF
.size:
        dec hl
        ld a,h
        or l
        ret z
        ld (FhSectors),hl
        ld (FhLeft),hl
        ; Сектор FAT подсказки: кластер / 128 (в секторе 128 записей по 4 байта).
        ld hl,(FREE_HINT)
        ld de,(FREE_HINT+2)
        ld b,7
.shift:
        srl d
        rr e
        rr h
        rr l
        djnz .shift
        ld a,d
        or e
        jr nz,.start                    ; подсказка за пределом счёта — с начала
        ld de,(FhSectors)
        push hl
        or a
        sbc hl,de
        pop hl
        jr c,.ready
.start:
        ld hl,0
.ready:
        ld (FhSector),hl
        ld a,1
        ld (FhActive),a
        ret

; Один шаг поиска: прочитать один сектор FAT. Портит все регистры и буфер сектора.
FhStep:
        ld a,(FhActive)
        or a
        ret z
        xor a
        ld (FastCacheValid),a
        ld hl,(FhSector)
        ld (ScanLba),hl
        ld hl,0
        ld (ScanLba+2),hl
        ld hl,ScanLba
        ld de,ScanFatStart
        call ScanAdd32
        ld bc,ScanBuffer
        call ScanReadLba
        jr nz,.stop                     ; карта не читается: разберётся сама запись
        call FhCount                    ; C — свободных (до FhWant), B — номер первой записи
        ld a,c
        or a
        jr z,.next
        ld hl,FhWant
        cp (hl)
        jr nc,.take
        ld a,(FhFound)                  ; места мало: запомнить первое такое и искать дальше
        or a
        jr nz,.next
        inc a
        ld (FhFound),a
        call FhCluster
        ld (FhSpare),hl
        ld (FhSpare+2),de
.next:
        ld hl,(FhLeft)
        dec hl
        ld (FhLeft),hl
        ld a,h
        or l
        jr z,.spare                     ; обошли всю таблицу
        ld hl,(FhSector)
        inc hl
        ld de,(FhSectors)
        push hl
        or a
        sbc hl,de
        pop hl
        jr c,.sector
        ld hl,0
.sector:
        ld (FhSector),hl
        ret
.take:
        call FhCluster
        jr .store
.spare:
        ld a,(FhFound)
        or a
        jr z,.stop                      ; свободного места нет совсем
        ld hl,(FhSpare)
        ld de,(FhSpare+2)
.store:
        ld (FREE_HINT),hl
        ld (FREE_HINT+2),de
.stop:
        xor a
        ld (FhActive),a
        ret

; Свободные записи в секторе FAT (ScanBuffer): C — сколько, счёт до FhWant; B — номер первой.
FhCount:
        ld hl,ScanBuffer
        ld d,128                        ; осталось записей
        ld bc,0
.entry:
        ld a,(hl)
        inc l
        or (hl)
        inc l
        or (hl)
        inc l
        or (hl)
        inc hl
        jr z,.free
        dec d
        jr nz,.entry
        ret
.free:
        ld a,c
        or a
        jr nz,.more
        ld a,128                        ; первая свободная: её номер — 128 − осталось
        sub d
        ld b,a
.more:
        inc c
        ld a,(FhWant)
        cp c
        ret z
        dec d
        jr nz,.entry
        ret

; DE:HL = FhSector * 128 + B — номер кластера.
FhCluster:
        ld hl,(FhSector)
        ld e,h                          ; × 256
        ld h,l
        ld l,0
        ld d,0
        srl e                           ; ÷ 2
        rr h
        rr l
        ld a,l
        or b
        ld l,a
        ret

FhSector:       dw 0                    ; какой сектор FAT смотрим
FhSectors:      dw 0                    ; сколько их всего (без последнего)
FhLeft:         dw 0                    ; сколько осталось
FhSpare:        dd 0                    ; первое место, где свободных меньше FhWant
FhFound:        db 0                    ; 1 — FhSpare есть
FhWant:         db 16                   ; сколько свободных кластеров в секторе FAT считать местом
FhActive:       db 0                    ; 1 — поиск идёт
FhMask:         db FH_LOADING           ; как часто делать шаг (маска счётчика KeyDivider)
