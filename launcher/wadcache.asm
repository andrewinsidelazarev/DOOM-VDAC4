; USB OTG. До меню опрашиваем все IWAD, затем один раз запрашиваем согласие.
; 77 ["W?",размер,имя,0] — проверить, ["WY",размер,имя,0] — установить.
; 77 [] — опрос. F7 [состояние, проценты]. При смене файла SelectWad
; сбрасывает WadSelected, чтобы ServeRead заново выбрал файл на SD.
; SPDX-License-Identifier: GPL-2.0-or-later
WadCache:
        ld hl,(FtFill)
        ld (CacheBase),hl
        xor a
        ld (CacheIndex),a
        ld (CacheCount),a
        ld hl,CacheNames
        ld (CacheEnd),hl
        ld a,'?'
        ld (CacheOp),a
.probe:
        ld a,(CacheIndex)
        call SelectWad
        jp z,CacheFailedScreen
        call CacheRequest
        or a
        jp z,CacheDone                 ; USB нет или команда не поддержана
        cp 4
        jp z,CacheFailedScreen
        cp 2
        jr nz,.next
        ld a,(CacheCount)
        ld e,a
        ld d,0
        ld hl,CacheList
        add hl,de
        ld a,(CacheIndex)
        ld (hl),a
        ld de,(CacheEnd)
        ld a,(CacheCount)
        or a
        jr z,.name
        ld a,','
        ld (de),a
        inc de
        ld a,' '
        ld (de),a
        inc de
.name:
        ld hl,WadConfig+4
.copy:
        ld a,(hl)
        ld (de),a
        or a
        jr z,.added
        inc hl
        inc de
        jr .copy
.added:
        ld (CacheEnd),de
        ld hl,CacheCount
        inc (hl)
.next:
        ld hl,CacheIndex
        inc (hl)
        ld a,(MenuCount)
        cp (hl)
        jr nz,.probe
        ld a,(CacheCount)
        or a
        jp z,CacheDone
        ld hl,CacheNames
        ld (FtFooter),hl
        jp CacheAsk

CacheRequest:
        ld hl,CacheTag
        ld bc,(ConfigLength)
        inc bc
        inc bc
.send:
        ld a,3
        ld (CacheTries),a
.transmit:
        ld a,#77
        call Proto_Send
        ; Не ждать через WaitLong: перед F7 может прийти запрос E4.
        ld de,1024
.wait:
        push de
        call Proto_Poll
        pop de
        jr nc,.idle
        cp #F7
        jr z,.status
        cp RESP_ERROR
        jr z,.unsupported
        cp #E4
        jr nz,.idle
        push de
        call ServeRead
        pop de
.idle:
        dec de
        ld a,d
        or e
        jr z,.retry
        ld a,e
        and 63
        jr nz,.wait
        push de
        call FtTick
        pop de
        jr .wait
.retry:
        ; Потеря F7 не должна запускать копирование заново. Переспросить
        ; только состояние, даже если исходный пакет был подтверждением Y.
        ld hl,CacheTries
        dec (hl)
        jr z,.unsupported              ; старый ELF без ответа
        ld bc,0
        jr .transmit
.unsupported:
        xor a
        ret
.status:
        ld hl,(ProtoRxLen)
        ld de,2
        or a
        sbc hl,de
        jr nz,.unsupported
        ld a,(ProtoBuf)
        cp 1                            ; проверка
        jr z,.poll
        cp 5                            ; идёт запись
        ret nz                          ; 0 — SD, 2 — нет копии, 3 — готово, 4 — ошибка
        ld a,(ProtoBuf+1)
        cp 101
        jr nc,.poll
        ld de,FILL_W/2
        call FtMul8
        ld de,50
        call FtDiv
        ld (FtFill),hl
.poll:
        ; Обслуживать E4 между опросами. Не слать запрос статуса на каждый
        ; килобайт и не тормозить передачу ожиданием следующего кадра.
        call FtTick
        ld de,32
.events:
        push de
        call Proto_Poll
        jr nc,.next
        cp #E4
        call z,ServeRead
.next:
        pop de
        dec de
        ld a,d
        or e
        jr nz,.events
        ld hl,0
        ld bc,0
        jp .send
CacheAsk:
        ld a,(FtOk)
        or a
        jp z,CacheDone
        ld a,(FtFontOk)
        or a
        jp z,CacheDone                  ; не ждать невидимого ответа
        ld hl,CacheQuestion
        ld (FtStatusPtr),hl
        call Ps2Drain
        call CacheShow
        jp c,CacheDone
.key:
        call FtTick
        call Ps2Open
.byte:
        in a,(c)
        or a
        jr z,.key
        cp #F0
        jr z,.prefix
        cp #E0
        jr z,.prefix
        ld e,a
        ld hl,Ps2Break
        ld a,(hl)
        ld (hl),0
        or a
        jr nz,.byte
        ld a,e
        cp #31                          ; N
        jr z,.no
        cp #76                          ; Esc
        jr z,.no
        cp #35                          ; Y, только нажатие
        jr nz,.byte
        call Ps2Drain
        xor a
        ld (CacheIndex),a
        ld a,'Y'
        ld (CacheOp),a
.install:
        ld a,(CacheIndex)
        ld e,a
        ld d,0
        ld hl,CacheList
        add hl,de
        ld a,(hl)
        call SelectWad
        jp z,CacheFailedScreen
        ld hl,WadConfig+4
        ld (FtFooter),hl
        ld hl,CacheInstalling
        ld (FtStatusPtr),hl
        ld hl,0
        ld (FtFill),hl
        ld (FtShown),hl
        call CacheRequest
        cp 3
        jr nz,CacheFailedScreen
        ld hl,FILL_W
        ld (FtFill),hl
        ld (FtShown),hl
        call CacheShow
        ld hl,CacheIndex
        inc (hl)
        ld a,(CacheCount)
        cp (hl)
        jr nz,.install
        jr CacheDone
.prefix:
        ld a,1
        ld (Ps2Break),a
        jp .byte
.no:
        call Ps2Drain
        jr CacheDone
CacheFailedScreen:
        ld hl,WadConfig+4
        ld (FtFooter),hl
        ld hl,CacheFailed
        ld (FtStatusPtr),hl
        call CacheShow
        jr c,CacheDone
        ld hl,100
.delay:
        push hl
        ld bc,5000
        call FtDelay
        call FtTick
        pop hl
        dec hl
        ld a,h
        or l
        jr nz,.delay
CacheDone:
        ld hl,0
        ld (FtFooter),hl
        ld hl,FtStatus
        ld (FtStatusPtr),hl
        ld hl,(CacheBase)
        ld (FtFill),hl
        ld de,(FtShown)
        or a
        sbc hl,de
        ret nc
        ld hl,(CacheBase)
        ld (FtShown),hl
        ret

; Сначала вывести вопрос, затем принимать клавиши. CF — нет смены кадров.
CacheShow:
        ld a,(FtOk)
        or a
        scf
        ret z
        ld hl,(FtLastDraw)
        ld (MenuFrame),hl
        ld bc,0
.wait:
        push bc
        call FtTick
        pop bc
        ld hl,(FtLastDraw)
        ld de,(MenuFrame)
        or a
        sbc hl,de
        jr nz,.shown
        dec bc
        ld a,b
        or c
        jr nz,.wait
        scf
        ret
.shown:
        or a
        ret

CacheQuestion: db "Install WAD to Flash drive cache? (Y/N)",0
CacheInstalling: db "Installing WAD to Flash drive cache",0
CacheFailed: db "USB cache failed. Loading from SD",0
CacheBase: dw 0
CacheTries: db 0
CacheIndex: db 0
CacheCount: db 0
CacheList: ds WAD_ITEMS
CacheEnd: dw 0
CacheNames: ds 12 * WAD_ITEMS
