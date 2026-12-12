#include <libusb-1.0/libusb.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define SAMSUNG_VID 0x04e8
#define GOOGLE_VID  0x18d1

#define AOA_GET_PROTOCOL 51
#define AOA_SEND_STRING  52
#define AOA_START        53

static volatile sig_atomic_t keep_running = 1;

static void handle_sig(int sig) {
    (void)sig;
    keep_running = 0;
}

static int is_aoa_device(uint16_t vid, uint16_t pid) {
    return vid == GOOGLE_VID && (pid == 0x2d00 || pid == 0x2d01 || pid == 0x2d04 || pid == 0x2d05);
}

static int send_aoa_string(libusb_device_handle *h, uint16_t index, const char *str) {
    return libusb_control_transfer(
        h,
        LIBUSB_ENDPOINT_OUT | LIBUSB_REQUEST_TYPE_VENDOR,
        AOA_SEND_STRING,
        0,
        index,
        (unsigned char *)str,
        (uint16_t)(strlen(str) + 1),
        2000
    );
}

static libusb_device_handle *find_target(libusb_context *ctx, int *out_is_aoa) {
    libusb_device **list = NULL;
    ssize_t cnt = libusb_get_device_list(ctx, &list);
    libusb_device_handle *found = NULL;

    for (ssize_t i = 0; i < cnt; i++) {
        struct libusb_device_descriptor desc;
        if (libusb_get_device_descriptor(list[i], &desc) != 0) continue;

        if (is_aoa_device(desc.idVendor, desc.idProduct)) {
            if (libusb_open(list[i], &found) == 0) {
                *out_is_aoa = 1;
                break;
            }
        } else if (desc.idVendor == SAMSUNG_VID && desc.idProduct != 0xa057) {
            if (libusb_open(list[i], &found) == 0) {
                *out_is_aoa = 0;
                break;
            }
        }
    }

    libusb_free_device_list(list, 1);
    return found;
}

static int find_bulk_endpoints(libusb_device *dev, uint8_t *ep_in, uint8_t *ep_out) {
    struct libusb_config_descriptor *cfg = NULL;
    if (libusb_get_active_config_descriptor(dev, &cfg) != 0) return -1;

    *ep_in = 0;
    *ep_out = 0;
    if (cfg->bNumInterfaces > 0) {
        const struct libusb_interface_descriptor *iface = &cfg->interface[0].altsetting[0];
        for (int i = 0; i < iface->bNumEndpoints; i++) {
            uint8_t addr = iface->endpoint[i].bEndpointAddress;
            uint8_t attr = iface->endpoint[i].bmAttributes & LIBUSB_TRANSFER_TYPE_MASK;
            if (attr == LIBUSB_TRANSFER_TYPE_BULK) {
                if ((addr & LIBUSB_ENDPOINT_DIR_MASK) == LIBUSB_ENDPOINT_IN && *ep_in == 0) {
                    *ep_in = addr;
                } else if ((addr & LIBUSB_ENDPOINT_DIR_MASK) == LIBUSB_ENDPOINT_OUT && *ep_out == 0) {
                    *ep_out = addr;
                }
            }
        }
    }
    libusb_free_config_descriptor(cfg);
    return (*ep_in && *ep_out) ? 0 : -1;
}

int main(void) {
    signal(SIGINT, handle_sig);
    signal(SIGTERM, handle_sig);

    libusb_context *ctx = NULL;
    if (libusb_init(&ctx) != 0) {
        fprintf(stderr, "libusb_init failed\n");
        return 1;
    }

    uint8_t in_buf[64 * 1024];
    uint8_t out_buf[16 * 1024];

    while (keep_running) {
        int is_aoa = 0;
        libusb_device_handle *h = find_target(ctx, &is_aoa);
        if (!h) {
            usleep(1000000);
            continue;
        }

        if (!is_aoa) {
            uint8_t proto_buf[2] = {0, 0};
            int r = libusb_control_transfer(
                h,
                LIBUSB_ENDPOINT_IN | LIBUSB_REQUEST_TYPE_VENDOR,
                AOA_GET_PROTOCOL,
                0,
                0,
                proto_buf,
                sizeof(proto_buf),
                2000
            );
            uint16_t proto = (r >= 2) ? (uint16_t)(proto_buf[0] | (proto_buf[1] << 8)) : 0;
            if (proto < 1) {
                libusb_close(h);
                usleep(1000000);
                continue;
            }
            send_aoa_string(h, 0, "Transfer");
            send_aoa_string(h, 1, "MacHost");
            send_aoa_string(h, 2, "Transfer Mac USB Receiver");
            send_aoa_string(h, 3, "1.0");
            send_aoa_string(h, 4, "https://localhost");
            send_aoa_string(h, 5, "0001");

            libusb_control_transfer(
                h,
                LIBUSB_ENDPOINT_OUT | LIBUSB_REQUEST_TYPE_VENDOR,
                AOA_START,
                0,
                0,
                NULL,
                0,
                2000
            );
            libusb_close(h);
            fprintf(stderr, "[aoa-bridge] Switched device to AOA mode\n");
            usleep(800000);
            continue;
        }

        libusb_set_auto_detach_kernel_driver(h, 1);
        if (libusb_claim_interface(h, 0) != 0) {
            libusb_close(h);
            usleep(500000);
            continue;
        }

        uint8_t ep_in = 0, ep_out = 0;
        if (find_bulk_endpoints(libusb_get_device(h), &ep_in, &ep_out) != 0) {
            libusb_release_interface(h, 0);
            libusb_close(h);
            usleep(500000);
            continue;
        }

        fprintf(stderr, "[aoa-bridge] Connected (IN=0x%02x OUT=0x%02x)\n", ep_in, ep_out);

        while (keep_running) {
            int transferred = 0;
            int r = libusb_bulk_transfer(h, ep_in, in_buf, sizeof(in_buf), &transferred, 25);
            if (r == 0 && transferred > 0) {
                ssize_t off = 0;
                while (off < transferred) {
                    ssize_t w = write(STDOUT_FILENO, in_buf + off, (size_t)(transferred - off));
                    if (w <= 0) break;
                    off += w;
                }
            } else if (r != 0 && r != LIBUSB_ERROR_TIMEOUT) {
                fprintf(stderr, "[aoa-bridge] USB IN disconnected (%s)\n", libusb_error_name(r));
                break;
            }

            while (keep_running) {
                struct pollfd pfd = { .fd = STDIN_FILENO, .events = POLLIN };
                if (poll(&pfd, 1, 0) <= 0 || !(pfd.revents & POLLIN)) {
                    break;
                }
                ssize_t n = read(STDIN_FILENO, out_buf, sizeof(out_buf));
                if (n > 0) {
                    int sent = 0;
                    int wr = libusb_bulk_transfer(h, ep_out, out_buf, (int)n, &sent, 2000);
                    if (wr != 0 && wr != LIBUSB_ERROR_TIMEOUT) {
                        fprintf(stderr, "[aoa-bridge] USB OUT error (%s)\n", libusb_error_name(wr));
                        keep_running = 0;
                        break;
                    }
                } else if (n == 0) {
                    keep_running = 0;
                    break;
                } else {
                    break;
                }
            }
        }

        libusb_release_interface(h, 0);
        libusb_close(h);
        // Exit after a USB session ends so Node cleanly resets AOA frame state and respawns.
        break;
    }

    libusb_exit(ctx);
    return 0;
}
