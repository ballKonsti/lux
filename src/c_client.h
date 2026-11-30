/* Single translation unit for lux-client (translated by build.zig). */
#pragma once

#include <sys/socket.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <fcntl.h>
#include <unistd.h>
#include <time.h>
#include <string.h>
#include <errno.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>

#include <wayland-client.h>
#include "xdg-shell.h"
#include "linux-dmabuf-v1.h"
#include "pointer-constraints-v1.h"

#include <va/va.h>
#include <va/va_drm.h>
#include <va/va_drmcommon.h>

#include <libavcodec/avcodec.h>
#include <libavutil/avutil.h>
#include <libavutil/opt.h>
#include <libavutil/error.h>
#include <libavutil/imgutils.h>
#include <libavutil/hwcontext.h>
#include <libavutil/hwcontext_vaapi.h>
