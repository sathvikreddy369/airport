#include <libusb-1.0/libusb.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#define SAMSUNG_VID 0x04e8
#define GOOGLE_VID  0x18d1
#define AOA_PID_1   0x2d00
#define AOA_PID_2   0x2d01
#define AOA_PID_ADB 0x2d01

#define AOA_GET_PROTOCOL  51
#define AOA_SEND_STRING   52
#define AOA_START         53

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

static int is_aoa_device(uint16_t vid, uint16_t pid) {
    return vid == GOOGLE_VID && (pid == 0x2d00 || pid == 0x2d01 || pid == 0x2d04 || pid == 0x2d05);
}

static libusb_device_handle *find_device(libusb_context *ctx, int *out_is_aoa, uint16_t *out_vid, uint16_t *out_pid) {
    libusb_device **list = NULL;
    ssize_t cnt = libusb_get_device_list(ctx, &list);
    libusb_device_handle *found = NULL;

    for (ssize_t i = 0; i < cnt; i++) {
        struct libusb_device_descriptor desc;
        if (libusb_get_device_descriptor(list[i], &desc) != 0) continue;

        if (is_aoa_device(desc.idVendor, desc.idProduct)) {
            if (libusb_open(list[i], &found) == 0) {
                *out_is_aoa = 1;
                *out_vid = desc.idVendor;
                *out_pid = desc.idProduct;
                break;
            }
        } else if (desc.idVendor == SAMSUNG_VID) {
            // Skip audio-only accessories (e.g. USB-C earphones 0xa057)
            if (desc.idProduct == 0xa057) continue;
            if (libusb_open(list[i], &found) == 0) {
                *out_is_aoa = 0;
                *out_vid = desc.idVendor;
                *out_pid = desc.idProduct;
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

int main(int argc, char **argv) {
    const char *out_path = argc > 1 ? argv[1] : "aoa-received.bin";
    libusb_context *ctx = NULL;
    if (libusb_init(&ctx) != 0) {
        fprintf(stderr, "Failed to init libusb\n");
        return 1;
    }

    int is_aoa = 0;
    uint16_t vid = 0, pid = 0;
    libusb_device_handle *h = find_device(ctx, &is_aoa, &vid, &pid);
    if (!h) {
        fprintf(stderr, "No Samsung/AOA USB device found.\n");
        libusb_exit(ctx);
        return 1;
    }

    printf("Found USB device %04x:%04x (aoa=%d)\n", vid, pid, is_aoa);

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
        if (r < 2) {
            fprintf(stderr, "AOA_GET_PROTOCOL failed: %s\n", libusb_error_name(r));
            libusb_close(h);
            libusb_exit(ctx);
            return 1;
        }
        uint16_t proto = (uint16_t)(proto_buf[0] | (proto_buf[1] << 8));
        printf("Phone AOA protocol version: %u\n", proto);
        if (proto < 1) {
            fprintf(stderr, "AOA not supported\n");
            libusb_close(h);
            libusb_exit(ctx);
            return 1;
        }

        send_aoa_string(h, 0, "Transfer");
        send_aoa_string(h, 1, "MacHost");
        send_aoa_string(h, 2, "Transfer Mac AOA Prototype");
        send_aoa_string(h, 3, "1.0");
        send_aoa_string(h, 4, "https://localhost");
        send_aoa_string(h, 5, "0001");

        r = libusb_control_transfer(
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
        if (r < 0) {
            fprintf(stderr, "AOA_START failed: %s\n", libusb_error_name(r));
            libusb_exit(ctx);
            return 1;
        }

        printf("Sent AOA_START, waiting for re-enumeration...\n");
        h = NULL;
        for (int attempt = 0; attempt < 30; attempt++) {
            usleep(200000);
            h = find_device(ctx, &is_aoa, &vid, &pid);
            if (h && is_aoa) break;
            if (h) {
                libusb_close(h);
                h = NULL;
            }
        }
        if (!h || !is_aoa) {
            fprintf(stderr, "Timed out waiting for AOA device.\n");
            libusb_exit(ctx);
            return 1;
        }
        printf("Re-enumerated in AOA mode: %04x:%04x\n", vid, pid);
    }

    libusb_set_auto_detach_kernel_driver(h, 1);
    int r = libusb_claim_interface(h, 0);
    if (r != 0) {
        fprintf(stderr, "claim_interface(0) failed: %s\n", libusb_error_name(r));
        libusb_close(h);
        libusb_exit(ctx);
        return 1;
    }

    uint8_t ep_in = 0, ep_out = 0;
    if (find_bulk_endpoints(libusb_get_device(h), &ep_in, &ep_out) != 0) {
        fprintf(stderr, "Could not find bulk IN/OUT endpoints\n");
        libusb_release_interface(h, 0);
        libusb_close(h);
        libusb_exit(ctx);
        return 1;
    }
    printf("Bulk endpoints: IN=0x%02x OUT=0x%02x\n", ep_in, ep_out);
    printf("Waiting for bulk payload from F54 (saving to %s)...\n", out_path);

    uint8_t buf[64 * 1024];
    int transferred = 0;
    uint64_t expected_len = 0;
    uint64_t received = 0;
    int got_header = 0;
    FILE *fp = fopen(out_path, "wb");
    if (!fp) {
        perror("fopen");
        libusb_release_interface(h, 0);
        libusb_close(h);
        libusb_exit(ctx);
        return 1;
    }

    struct timespec t0, t1;
    clock_gettime(CLOCK_MONOTONIC, &t0);

    while (!got_header || received < expected_len) {
        r = libusb_bulk_transfer(h, ep_in, buf, sizeof(buf), &transferred, 30000);
        if (r == LIBUSB_ERROR_TIMEOUT) {
            continue;
        }
        if (r != 0) {
            fprintf(stderr, "bulk_transfer failed: %s\n", libusb_error_name(r));
            break;
        }
        if (transferred <= 0) continue;

        int offset = 0;
        if (!got_header) {
            if (transferred < 8) {
                fprintf(stderr, "Header too short (%d bytes)\n", transferred);
                break;
            }
            for (int i = 0; i < 8; i++) {
                expected_len = (expected_len << 8) | buf[i];
            }
            got_header = 1;
            offset = 8;
            printf("Incoming payload: %llu bytes\n", (unsigned long long)expected_len);
        }
        int data_bytes = transferred - offset;
        if (data_bytes > 0) {
            fwrite(buf + offset, 1, (size_t)data_bytes, fp);
            received += (uint64_t)data_bytes;
        }
    }

    clock_gettime(CLOCK_MONOTONIC, &t1);
    fclose(fp);

    double elapsed = (t1.tv_sec - t0.tv_sec) + (t1.tv_nsec - t0.tv_nsec) / 1e9;
    if (got_header && received == expected_len) {
        double mbps = elapsed > 0 ? (received / (1024.0 * 1024.0)) / elapsed : 0.0;
        printf("SUCCESS: Received %llu bytes in %.2fs (%.2f MB/s)\n",
               (unsigned long long)received, elapsed, mbps);
    } else {
        fprintf(stderr, "INCOMPLETE: got %llu / %llu bytes\n",
                (unsigned long long)received, (unsigned long long)expected_len);
    }

    libusb_release_interface(h, 0);
    libusb_close(h);
    libusb_exit(ctx);
    return (got_header && received == expected_len) ? 0 : 1;
}
