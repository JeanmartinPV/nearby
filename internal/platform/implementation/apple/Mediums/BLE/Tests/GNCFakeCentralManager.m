// Copyright 2023 Google LLC
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     https://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

#import "internal/platform/implementation/apple/Mediums/BLE/Tests/GNCFakeCentralManager.h"

#import <CoreBluetooth/CoreBluetooth.h>
#import <Foundation/Foundation.h>
#import <XCTest/XCTest.h>

#import "internal/platform/implementation/apple/Mediums/BLE/GNCCentralManager.h"
#import "internal/platform/implementation/apple/Mediums/BLE/Tests/GNCFakePeripheral.h"

@implementation GNCFakeCentralManager {
  CBManagerState _state;
  NSArray<CBUUID *> *_serviceUUIDs;
  NSDictionary<NSUUID *, GNCFakePeripheral *> *_peripherals;
  NSMutableArray<NSUUID *> *_connectionAttemptPeripheralIdentifiers;
  NSMutableArray<NSUUID *> *_cancelledPeripheralIdentifiers;
  NSMutableArray<dispatch_block_t> *_heldEvents;
}

@synthesize centralDelegate;

- (instancetype)init {
  self = [super init];
  if (self) {
    _state = CBManagerStateUnknown;
    _connectionAttemptPeripheralIdentifiers = [NSMutableArray array];
    _cancelledPeripheralIdentifiers = [NSMutableArray array];
    _heldEvents = [NSMutableArray array];
    // Add a fake peripheral
    NSUUID *identifier =
        [[NSUUID alloc] initWithUUIDString:@"11111111-1111-1111-1111-111111111111"];
    _peripherals = [NSMutableDictionary
        dictionaryWithObject:[[GNCFakePeripheral alloc] initWithIdentifier:identifier]
                      forKey:identifier];
  }
  return self;
}

- (CBManagerState)state {
  return _state;
}

- (void)scanForPeripheralsWithServices:(nullable NSArray<CBUUID *> *)serviceUUIDs
                               options:(nullable NSDictionary<NSString *, id> *)options {
  _serviceUUIDs = serviceUUIDs;
}

- (void)connectPeripheral:(id<GNCPeripheral>)peripheral
                  options:(nullable NSDictionary<NSString *, id> *)options {
  [_connectionAttemptPeripheralIdentifiers addObject:peripheral.identifier];
  if (_leavesConnectionsPending) {
    return;
  }
  // Held events capture the fake weakly: the delegate, which owns it, may be gone by then.
  __weak __typeof__(self) weakSelf = self;
  NSError *error = _didFailToConnectPeripheralError;
  if (error) {
    [self deliverOrHoldEvent:^{
      __typeof__(self) strongSelf = weakSelf;
      [strongSelf.centralDelegate gnc_centralManager:strongSelf
                          didFailToConnectPeripheral:peripheral
                                               error:error];
    }];
    return;
  }
  [self deliverOrHoldEvent:^{
    __typeof__(self) strongSelf = weakSelf;
    [strongSelf.centralDelegate gnc_centralManager:strongSelf didConnectPeripheral:peripheral];
  }];
}

- (void)cancelPeripheralConnection:(id<GNCPeripheral>)peripheral {
  [_cancelledPeripheralIdentifiers addObject:peripheral.identifier];
  __weak __typeof__(self) weakSelf = self;
  [self deliverOrHoldEvent:^{
    __typeof__(self) strongSelf = weakSelf;
    [strongSelf.centralDelegate gnc_centralManager:strongSelf
                           didDisconnectPeripheral:peripheral
                                             error:nil];
  }];
}

- (void)deliverOrHoldEvent:(dispatch_block_t)event {
  if (_holdsTerminalEvents) {
    [_heldEvents addObject:event];
    return;
  }
  event();
}

- (void)stopScan {
}

- (NSArray<CBPeripheral *> *)retrievePeripheralsWithIdentifiers:(NSArray<NSUUID *> *)identifiers {
  NSMutableArray<CBPeripheral *> *peripherals = [NSMutableArray array];
  for (NSUUID *identifier in identifiers) {
    if (_peripherals[identifier]) {
      [peripherals addObject:(CBPeripheral *)_peripherals[identifier]];
    }
  }
  return peripherals;
}

#pragma mark - Testing Helpers

- (NSArray<CBUUID *> *)serviceUUIDs {
  return _serviceUUIDs;
}

- (NSArray<NSUUID *> *)connectionAttemptPeripheralIdentifiers {
  return [_connectionAttemptPeripheralIdentifiers copy];
}

- (NSArray<NSUUID *> *)cancelledPeripheralIdentifiers {
  return [_cancelledPeripheralIdentifiers copy];
}

- (NSUInteger)heldEventCount {
  return _heldEvents.count;
}

- (void)deliverHeldEvents {
  NSArray<dispatch_block_t> *events = [_heldEvents copy];
  [_heldEvents removeAllObjects];
  for (dispatch_block_t event in events) {
    event();
  }
}

- (void)dropHeldEvents {
  [_heldEvents removeAllObjects];
}

- (void)simulateCentralManagerDidUpdateState:(CBManagerState)fakeState {
  _state = fakeState;
  [centralDelegate gnc_centralManagerDidUpdateState:self];
}

- (void)simulateCentralManagerDidDiscoverPeripheral:(id<GNCPeripheral>)peripheral
                                  advertisementData:
                                      (NSDictionary<NSString *, id> *)advertisementData {
  [centralDelegate gnc_centralManager:self
                didDiscoverPeripheral:peripheral
                    advertisementData:advertisementData
                                 RSSI:[NSNumber numberWithInt:0]];
}

- (void)simulateCentralManagerDidDisconnectPeripheral:(id<GNCPeripheral>)peripheral {
  [centralDelegate gnc_centralManager:self didDisconnectPeripheral:peripheral error:nil];
}

@end
