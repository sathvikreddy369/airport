#import <Foundation/Foundation.h>
#import <CoreBluetooth/CoreBluetooth.h>
#include <stdint.h>
#include <stdio.h>
#include <unistd.h>

static NSString *const kServiceUUID = @"7A100001-3B6E-4A2C-9E1D-000000000001";
static NSString *const kWriteCharUUID = @"7A100002-3B6E-4A2C-9E1D-000000000001";
static NSString *const kNotifyCharUUID = @"7A100003-3B6E-4A2C-9E1D-000000000001";

@interface TransferBlePeripheral : NSObject <CBPeripheralManagerDelegate>
@property (nonatomic, strong) CBPeripheralManager *manager;
@property (nonatomic, strong) CBMutableCharacteristic *writeChar;
@property (nonatomic, strong) CBMutableCharacteristic *notifyChar;
@property (nonatomic, strong) NSMutableDictionary<NSUUID *, NSMutableData *> *buffers;
@property (nonatomic, strong) NSMutableSet<CBCentral *> *subscribers;
@property (nonatomic, assign) BOOL serviceAdded;
@end

@implementation TransferBlePeripheral

- (instancetype)init {
    self = [super init];
    if (self) {
        _buffers = [NSMutableDictionary dictionary];
        _subscribers = [NSMutableSet set];
        dispatch_queue_t q = dispatch_queue_create("com.sathvik.transfer.ble", DISPATCH_QUEUE_SERIAL);
        _manager = [[CBPeripheralManager alloc] initWithDelegate:self queue:q];
    }
    return self;
}

- (void)peripheralManagerDidUpdateState:(CBPeripheralManager *)peripheral {
    if (peripheral.state == CBManagerStatePoweredOn) {
        fprintf(stderr, "[ble-peripheral] Bluetooth powered on\n");
        if (!self.serviceAdded) {
            CBUUID *svcUUID = [CBUUID UUIDWithString:kServiceUUID];
            CBUUID *wrUUID = [CBUUID UUIDWithString:kWriteCharUUID];
            CBUUID *ntUUID = [CBUUID UUIDWithString:kNotifyCharUUID];

            self.writeChar = [[CBMutableCharacteristic alloc]
                initWithType:wrUUID
                properties:CBCharacteristicPropertyWrite | CBCharacteristicPropertyWriteWithoutResponse
                value:nil
                permissions:CBAttributePermissionsWriteable];

            self.notifyChar = [[CBMutableCharacteristic alloc]
                initWithType:ntUUID
                properties:CBCharacteristicPropertyNotify
                value:nil
                permissions:CBAttributePermissionsReadable];

            CBMutableService *svc = [[CBMutableService alloc] initWithType:svcUUID primary:YES];
            svc.characteristics = @[self.writeChar, self.notifyChar];
            [self.manager addService:svc];
            self.serviceAdded = YES;
        }
    } else {
        fprintf(stderr, "[ble-peripheral] Bluetooth state=%ld\n", (long)peripheral.state);
    }
}

- (void)peripheralManager:(CBPeripheralManager *)peripheral didAddService:(CBService *)service error:(NSError *)error {
    if (error) {
        fprintf(stderr, "[ble-peripheral] didAddService error: %s\n", error.localizedDescription.UTF8String);
        return;
    }
    [self.manager startAdvertising:@{
        CBAdvertisementDataServiceUUIDsKey: @[service.UUID],
        CBAdvertisementDataLocalNameKey: @"TransferMac"
    }];
}

- (void)peripheralManagerDidStartAdvertising:(CBPeripheralManager *)peripheral error:(NSError *)error {
    if (error) {
        fprintf(stderr, "[ble-peripheral] Advertising error: %s\n", error.localizedDescription.UTF8String);
    } else {
        fprintf(stderr, "[ble-peripheral] Advertising TransferMac (%s)\n", kServiceUUID.UTF8String);
    }
}

- (void)peripheralManager:(CBPeripheralManager *)peripheral central:(CBCentral *)central didSubscribeToCharacteristic:(CBCharacteristic *)characteristic {
    [self.subscribers addObject:central];
}

- (void)peripheralManager:(CBPeripheralManager *)peripheral central:(CBCentral *)central didUnsubscribeFromCharacteristic:(CBCharacteristic *)characteristic {
    [self.subscribers removeObject:central];
    [self.buffers removeObjectForKey:central.identifier];
}

- (void)peripheralManager:(CBPeripheralManager *)peripheral didReceiveWriteRequests:(NSArray<CBATTRequest *> *)requests {
    for (CBATTRequest *req in requests) {
        if ([req.characteristic.UUID isEqual:self.writeChar.UUID] && req.value.length > 0) {
            NSUUID *cid = req.central.identifier;
            NSMutableData *buf = self.buffers[cid];
            if (!buf) {
                buf = [NSMutableData data];
                self.buffers[cid] = buf;
            }
            [buf appendData:req.value];

            while (buf.length >= 4) {
                const uint8_t *bytes = (const uint8_t *)buf.bytes;
                uint32_t msgLen = ((uint32_t)bytes[0] << 24) |
                                  ((uint32_t)bytes[1] << 16) |
                                  ((uint32_t)bytes[2] << 8) |
                                  ((uint32_t)bytes[3]);
                if (msgLen > 2 * 1024 * 1024) {
                    [buf setLength:0];
                    break;
                }
                if (buf.length < 4 + msgLen) break;

                NSData *frame = [buf subdataWithRange:NSMakeRange(0, 4 + msgLen)];
                [buf replaceBytesInRange:NSMakeRange(0, 4 + msgLen) withBytes:NULL length:0];

                fwrite(frame.bytes, 1, frame.length, stdout);
                fflush(stdout);
            }
        }
        [peripheral respondToRequest:req withResult:CBATTErrorSuccess];
    }
}

- (void)sendAckLine:(NSString *)line {
    NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
    if (!data || !self.notifyChar) return;
    [self.manager updateValue:data forCharacteristic:self.notifyChar onSubscribedCentrals:nil];
}

@end

int main(void) {
    @autoreleasepool {
        TransferBlePeripheral *ble = [[TransferBlePeripheral alloc] init];

        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            char line[4096];
            while (fgets(line, sizeof(line), stdin) != NULL) {
                NSString *s = [NSString stringWithUTF8String:line];
                if (s) {
                    [ble sendAckLine:s];
                }
            }
            exit(0);
        });

        [[NSRunLoop mainRunLoop] run];
    }
    return 0;
}
