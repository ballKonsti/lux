/* Single translation unit for lux-host (translated by build.zig, Zig 0.17 has no @cImport). */
#pragma once

#include <sys/socket.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/ioctl.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <fcntl.h>
#include <unistd.h>
#include <time.h>
#include <string.h>
#include <errno.h>
#include <poll.h>
#include <stdio.h>
#include <dlfcn.h>
#include <stdlib.h>

#include <linux/input.h>
#include <linux/uinput.h>

#include <wayland-client.h>
#include "wlr-screencopy-v1.h"

#include <libavcodec/avcodec.h>
#include <libavutil/avutil.h>
#include <libavutil/opt.h>
#include <libavutil/error.h>
#include <libavutil/pixdesc.h>
#include <libavutil/imgutils.h>
#include <libswscale/swscale.h>


