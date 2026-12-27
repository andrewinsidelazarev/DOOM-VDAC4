; Быстрая отдача кусков WAD в DOOM.ELF: порции до 8 КБ одной передачей DMA.
; SPDX-License-Identifier: GPL-2.0-or-later
;
; ЗАЧЕМ. WAD лежит на карте Evo, а читает его DOOM.ELF в ESP32: и при игре, и при установке копии
; на флешку USB. Раньше кусок шёл кадром 71 до 1016 байт, и каждый байт проходил через Z80
; (команда вывода в порт на байт). На плате это ~32 КБ/с (журнал 27.12.2026: 9508 КБ за 292 с) —
; DOOM II грузился почти пять минут, а установка двух WAD шла десять.
;
; КАК ТЕПЕРЬ. Z80 читает секторы карты прямо в буфер RAW_BUF и говорит ESP «возьми N байт отсюда»:
; байты забирает контроллер DMA TS-Config, без участия Z80 («ОЗУ → SPI»). Так уже ходят звук
; плеера, модули ELF, образы ядер и кэш картинок TSafari (launcher/imgcache.asm — оттуда этот код).
; Прошивка ESP пускает порции DMA в команду приложения, только если оно само это разрешило
; (zm_core_t::link_media, прошивка 0.1.121+, ABI 1.13) — DOOM.ELF разрешает их команде 71.
;
; ОБМЕН (числа — младшим байтом вперёд):
;   E4 [номер16][смещение32][длина16] — просьба ESP, как раньше; длина теперь до RAW_MAX.
;   71 порцией: запрос канала LINK_F_MEDIA [71][длина16][номер16][длина16 + #8000][сумма],
;      данные — одной передачей DMA. DOOM.ELF получает тело [номер][длина + #8000][сумма][данные].
;      Бит 15 в длине отличает порцию от кадра и говорит DOOM.ELF: «просить можно до 8 КБ».
;      Сумма — XOR всех байт данных: у порции DMA нет своей контрольной суммы (у кадра она есть).
;   71 кадром — [номер16][длина16][данные до 1016], как раньше: старая прошивка, старый DOOM.ELF
;      или порцию не взяли. Длина больше 1016 кадром не уходит: ответ с длиной 0, и DOOM.ELF
;      дальше просит по 1016.
; Первую просьбу DOOM.ELF шлёт короткой (до 1016) и переходит на длинные, только увидев порцию:
; старый загрузчик на длинную просьбу показал бы ошибку.

RAW_MAX         equ 8192                ; порция: 16 секторов (больше прошивка не берёт)
RAW_BUF         equ #C000               ; буфер порции — начало страницы RAW_PAGE (чётный адрес)
RAW_PAGE        equ #21                 ; своя страница ОЗУ: в окне #C000 обычно стоит страница #20
                                        ; (буфер сектора, карта секторов файла, буфер кадра), а эта
                                        ; встаёт туда на время чтения сектора и передачи DMA
RAW_TRIES       equ 3                   ; сколько раз подряд порция может не сойтись
LINK_F_MEDIA    equ #10                 ; запрос канала: порция DMA без суммы (raw media)
; DMA TS-Config. В zifi_spi.asm эти порты описаны под ключом ZIFI_SPI_DMA, а он — только для
; плагинов WC (там номер страницы окна знает WC); у нас страница порции своя — RAW_PAGE.
RDMA_SADDR      equ #1AAF               ; адрес источника: младший байт, за ним (#1BAF, #1CAF) —
                                        ; старший в пределах страницы и номер страницы
RDMA_LEN        equ #26AF               ; слов в блоке минус один
RDMA_CTR        equ #27AF               ; запуск; при чтении бит 7 — DMA занят
RDMA_NUM        equ #28AF               ; блоков минус один
RDMA_RAM_SPI    equ #82                 ; режим «ОЗУ → SPI»
RSPI_WRDMA      equ #03                 ; команды ведомого SPI ESP32: запись DMA,
RSPI_WR_DONE    equ #07                 ; конец записи

; Умеет ли прошивка порции DMA в команды приложения: признак #D7 и версия канала SPI (байты 61 и
; 62 общего буфера, сразу за байтом состояния) — версия 3 и выше (прошивка 0.1.121). Проверка —
; раз за запуск. Выход: A = RawMode: 1 — порциями, 2 — кадрами.
RawProbe:
        ld a,(RawMode)
        or a
        ret nz
        ld a,2
        ld (RawMode),a
        ld b,LINK_STATE_ADDR
        call SpiLink_OpenRead           ; A — байт состояния; следующие чтения — байты 61, 62
        in a,(c)                        ; признак прошивки VDAC4
        cp #D7
        jr nz,.close
        in a,(c)                        ; версия канала
        cp 3
        jr c,.close
        ld a,1
        ld (RawMode),a
.close:
        call SpiLink_Close
        ld a,(RawMode)
        ret

; Порция (Chunk) байт с RAW_BUF — в DOOM.ELF одной передачей DMA; номер просьбы — в RawSeq.
;   1. Запрос LINK_F_MEDIA с управлением [71][длина][номер][длина + #8000][сумма]. ESP отвечает
;      «готова» (LINK_S_PUT_READY), когда в её очереди есть место, — ждём не дольше ~1 с.
;      Если команде 71 порции не разрешены (DOOM.ELF старый), «готова» не будет никогда.
;   2. DMA «ОЗУ → SPI» целыми секторами: хвост последнего сектора за длиной ESP отбросит.
;   3. Запрос «записала» (LINK_F_PUT_DONE): ESP сверяет, сколько байт пришло, и отвечает
;      LINK_S_PUT_OK либо LINK_S_PUT_BAD — тогда всё снова, до RAW_TRIES раз.
; Выход: CF=0 — порция у ESP; CF=1 — не взята (вызывающий переходит на кадры).
; Портит AF, BC, DE, HL.
RawSend:
        ld a,RAW_PAGE                   ; буфер порции — в окно: его читают и сумма, и DMA
        call FastMap
        call RawPush
        push af
        ld a,FAST_PAGE                  ; в окне снова страница с картой секторов и буфером кадра
        call FastMap
        pop af
        ret
RawPush:
        ld hl,RAW_BUF
        ld bc,(Chunk)
        call RawXor
        ld (RawSum),a
        ld a,RAW_TRIES
        ld (RawLeft),a
.again:
        ld a,(SpiTxLen)                 ; накопленное в канале уходит раньше порции
        or a
        jr z,.empty
        call ZiFi_Flush
        ret c
        ld a,(SpiTxLen)
        or a
        scf
        ret nz
.empty:
        ld a,#71                        ; управление: команда, длина, номер, длина с признаком, сумма
        ld (SpiTxBuf),a
        ld hl,(Chunk)
        ld (SpiTxBuf+1),hl
        ld de,(RawSeq)
        ld (SpiTxBuf+3),de
        set 7,h
        ld (SpiTxBuf+5),hl
        ld a,(RawSum)
        ld (SpiTxBuf+7),a
        ld hl,(Chunk)                   ; секторов: (длина − 1) / 512 + 1
        dec hl
        ld a,h
        srl a
        inc a
        ld (RawSectors),a
        ld hl,600                       ; попыток по ~1,7 мс
        ld (RawWait),hl
.ask:
        ld a,8                          ; запрос забирает только управление
        ld (SpiTxLen),a
        ld hl,SpiRsp+3
        ld (SpiDest),hl                 ; данных в ответ не будет
        xor a
        ld (SpiRoom),a
        ld a,LINK_F_MEDIA
        call SpiLink_Turn
        ret c
        ld a,(SpiRsp)
        and LINK_S_PUT_READY
        jr nz,.ready
        ld hl,(RawWait)                 ; очередь ESP полна (или порции не разрешены) — подождать
        dec hl
        ld (RawWait),hl
        ld a,h
        or l
        scf
        ret z
        ld bc,1000                      ; ~1,7 мс при 14 МГц (прерывания запрещены — без HALT)
.pause:
        dec bc
        ld a,b
        or c
        jr nz,.pause
        jr .ask
.ready:
        ld hl,RAW_BUF                   ; источник DMA: окно #C000, страница RAW_PAGE
        ld bc,RDMA_SADDR
        out (c),l
        inc b
        ld a,h
        and #3F
        out (c),a
        inc b
        ld a,RAW_PAGE
        out (c),a
        ld b,high RDMA_LEN
        ld a,255                        ; блок — 256 слов (сектор)
        out (c),a
        ld b,high RDMA_NUM
        ld a,(RawSectors)
        dec a
        out (c),a
        ld a,SPI_SELECT_ESP
        out (ZIFI_SPI_CFG),a
        ld a,RSPI_WRDMA
        out (ZIFI_SPI_DATA),a
        in a,(ZIFI_SPI_DATA)            ; пошёл байт адреса
        in a,(ZIFI_SPI_DATA)            ; пошёл пустой байт
        ld bc,RDMA_CTR
        ld a,RDMA_RAM_SPI
        out (c),a
.dma:
        in a,(c)
        rla
        jr c,.dma
        ld a,SPI_SELECT_NONE
        out (ZIFI_SPI_CFG),a
        ld a,SPI_SELECT_ESP             ; конец записи — отдельная транзакция
        out (ZIFI_SPI_CFG),a
        ld a,RSPI_WR_DONE
        out (ZIFI_SPI_DATA),a
        in a,(ZIFI_SPI_DATA)
        ld a,SPI_SELECT_NONE
        out (ZIFI_SPI_CFG),a
        ld a,LINK_F_PUT_DONE            ; «записала»: ESP ставит порцию в очередь к DOOM.ELF
        call SpiLink_Send
        ret c
        ld a,(SpiRsp)
        and LINK_S_PUT_OK
        ret nz                          ; принята; CF=0
        ld hl,RawLeft                   ; байт пришло не столько: ещё раз
        dec (hl)
        jp nz,.again
        scf
        ret

; (Chunk) байт WAD со смещения Fx+4…Fx+7 — в буфер порции. Выход: Z — прочитано.
;   По карте секторов (FastEnabled) — целыми секторами прямо в буфер: смещение кратно 512 (за этим
;   следит ServeRead), хвост файла короче сектора читается целым сектором.
;   Через драйвер (файл слишком раздроблен для карты) — FILEX пишет в буфер сам; страница буфера
;   на это время стоит в окне: драйвер живёт в окнах #0000 и #4000 и окно #C000 не трогает.
RawRead:
        ld hl,RAW_BUF
        ld (Fx+8),hl
        ld a,(FastEnabled)
        or a
        jr nz,.map
        ld a,RAW_PAGE
        call FastMap
        call ReadAt
        push af
        ld a,FAST_PAGE
        call FastMap
        pop af
        ret
.map:
        ld a,RAW_PAGE
        ld (FastDestPage),a
        call FastReadAt
        push af
        xor a
        ld (FastDestPage),a
        pop af
        ret

; A = XOR BC байт по HL (BC — от 0 до 8192). По восемь байт за проход: ~15 тактов на байт,
; порция 8 КБ — около 9 мс на 14 МГц. Портит BC, E, HL.
RawXor:
        ld a,c
        and 7
        ld e,a                          ; хвост: байт сверх целых восьмёрок
        srl b
        rr c
        srl b
        rr c
        srl b
        rr c                            ; BC — восьмёрок (до 1024): B — сотни по 256, C — остаток
        xor a
        inc b                           ; внешний счётчик считает и неполную первую сотню
        inc c
        dec c
        jr z,.hundred                   ; C = 0: неполной сотни нет
.eight:
        xor (hl)
        inc hl
        xor (hl)
        inc hl
        xor (hl)
        inc hl
        xor (hl)
        inc hl
        xor (hl)
        inc hl
        xor (hl)
        inc hl
        xor (hl)
        inc hl
        xor (hl)
        inc hl
        dec c
        jr nz,.eight
.hundred:
        dec b
        jr nz,.eight                    ; ещё 256 восьмёрок (C = 0 — это 256 проходов)
        ld b,e
        inc b
        dec b
        ret z
.one:
        xor (hl)
        inc hl
        djnz .one
        ret

RawMode:        db 0                    ; 0 — не проверяли, 1 — порциями DMA, 2 — кадрами
RawSeq:         dw 0                    ; номер просьбы E4, на которую отвечает порция
RawSum:         db 0                    ; XOR данных порции
RawSectors:     db 0                    ; секторов в порции
RawLeft:        db 0                    ; осталось повторов порции
RawWait:        dw 0                    ; осталось ожиданий «готова»
