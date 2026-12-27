/* SPDX-License-Identifier: GPL-2.0-or-later */
#pragma once
#include <stdint.h>
#include <stddef.h>
/* Куски WAD с карты Evo (app.c). vd_sd_read — любой длины, ждёт до конца. vd_sd_begin и
 * vd_sd_end — одна просьба в два приёма: послать и позже забрать ответ (кусок с границы сектора,
 * не длиннее 8192 байт при vd_sd_fast и 1016 без него). */
size_t vd_sd_read(uint32_t offset,void *data,size_t size);
int vd_sd_begin(uint32_t offset,size_t size);
size_t vd_sd_end(void *data,int *bad);
void vd_sd_cancel(void);
int vd_sd_fast(void);
void vd_usb_reset(void);
int vd_usb_command(const uint8_t *p,unsigned length);
int vd_usb_select(const uint8_t *p,unsigned length);
void vd_usb_start(void);
void vd_usb_work(uint8_t *scratch);
int vd_usb_active(void);
int vd_usb_read(uint32_t offset,void *out,uint32_t length);
void vd_usb_close(void);
/* Настройки (DEFAULT.CFG, DOOM.CFG) на флешке, рядом с WAD — см. wadcache.c. */
int vd_usb_settings(void);
int vd_usb_load(const char *name,uint8_t **data,uint32_t *size);
int vd_usb_store(const char *name,const uint8_t *data,uint32_t size);
void vd_usb_forget(const char *name);
