// Copyright 2025 Google LLC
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

#import "internal/platform/implementation/apple/Mediums/BLE/Sockets/Source/Peripheral/GNSPeripheralServiceManager.h"

#import <XCTest/XCTest.h>
#import "third_party/objective_c/ocmock/v3/Source/OCMock/OCMock.h"

#import "internal/platform/implementation/apple/Mediums/BLE/Sockets/Source/Peripheral/GNSPeripheralManager+Private.h"
#import "internal/platform/implementation/apple/Mediums/BLE/Sockets/Source/Peripheral/GNSPeripheralServiceManager+Private.h"
#import "internal/platform/implementation/apple/Mediums/BLE/Sockets/Source/Shared/GNSATTRequest.h"
#import "internal/platform/implementation/apple/Mediums/BLE/Sockets/Source/Shared/GNSSocket+Private.h"
#import "internal/platform/implementation/apple/Mediums/BLE/Sockets/Source/Shared/GNSSocket.h"
#import "internal/platform/implementation/apple/Mediums/BLE/Sockets/Source/Shared/GNSWeavePacket.h"
#import "internal/platform/implementation/apple/Mediums/BLE/Sockets/Tests/Peripheral/GNSFakePeripheralManager.h"

// The default packet size.
static const NSInteger kPacketSize = 20;

// Fake CBCentral for testing.
@interface GNCFakeCBCentral : NSObject <NSCopying>
@property(nonatomic, readonly) NSUUID *identifier;
@property(nonatomic, readonly) NSUInteger maximumUpdateValueLength;

- (instancetype)initWithIdentifier:(NSUUID *)identifier
          maximumUpdateValueLength:(NSUInteger)maximumUpdateValueLength;

@end

@implementation GNCFakeCBCentral
- (instancetype)initWithIdentifier:(NSUUID *)identifier
          maximumUpdateValueLength:(NSUInteger)maximumUpdateValueLength {
  self = [super init];
  if (self) {
    _identifier = identifier;
    _maximumUpdateValueLength = maximumUpdateValueLength;
  }
  return self;
}

- (BOOL)isEqual:(id)object {
  if (self == object) {
    return YES;
  }
  if (![object isKindOfClass:[GNCFakeCBCentral class]]) {
    return NO;
  }
  GNCFakeCBCentral *other = (GNCFakeCBCentral *)object;
  return [_identifier isEqual:other.identifier];
}

- (NSUInteger)hash {
  return _identifier.hash;
}

- (id)copyWithZone:(NSZone *)zone {
  return self;
}

@end

// Fake CBATTRequest for testing.
@interface GNSFakeCBATTRequest : NSObject <GNSATTRequest>
@property(nonatomic) CBCentral *central;
@property(nonatomic) CBCharacteristic *characteristic;
@property(nonatomic) NSData *value;
@property(nonatomic) NSInteger offset;
@end

@implementation GNSFakeCBATTRequest
@end

@interface GNSFakeSocketDelegate : NSObject <GNSSocketDelegate>
@property(nonatomic) NSData *receivedData;
@property(nonatomic) XCTestExpectation *dataReceivedExpectation;
@property(nonatomic) XCTestExpectation *connectedExpectation;
@property(nonatomic) XCTestExpectation *disconnectExpectation;
@end

@implementation GNSFakeSocketDelegate
- (void)socket:(GNSSocket *)socket didReceiveData:(NSData *)data {
  self.receivedData = data;
  [self.dataReceivedExpectation fulfill];
}

- (void)socketDidConnect:(GNSSocket *)socket {
  [self.connectedExpectation fulfill];
}

- (void)socket:(GNSSocket *)socket didDisconnectWithError:(NSError *)error {
  [self.disconnectExpectation fulfill];
}
@end

@interface GNSPeripheralManager ()
- (instancetype)initWithPeripheralManager:(CBPeripheralManager *)peripheralManager;
@end

// Peripheral manager whose `-updateOutgoingCharacteristic:onSocket:` answers like CoreBluetooth's
// `-updateValue:forCharacteristic:onSubscribedCentrals:`, without a radio: it returns
// `updateValueResult`, which is NO while the transmit queue is full, after waiting
// `updateValueDelay`. It keeps the last update handler it was given, so a test can call it again.
@interface GNSTestUpdateValuePeripheralManager : GNSPeripheralManager
@property(atomic) BOOL updateValueResult;
@property(atomic) NSTimeInterval updateValueDelay;
@property(atomic) NSInteger updateValueCount;
@property(atomic, copy) GNSUpdateValueHandler lastUpdateValueHandler;
@end

@implementation GNSTestUpdateValuePeripheralManager

- (BOOL)updateOutgoingCharacteristic:(NSData *)data onSocket:(GNSSocket *)socket {
  @synchronized(self) {
    self.updateValueCount++;
  }
  NSTimeInterval delay = self.updateValueDelay;
  if (delay > 0) {
    [NSThread sleepForTimeInterval:delay];
  }
  return self.updateValueResult;
}

- (void)updateOutgoingCharOnSocket:(GNSSocket *)socket withHandler:(GNSUpdateValueHandler)handler {
  self.lastUpdateValueHandler = handler;
  [super updateOutgoingCharOnSocket:socket withHandler:handler];
}

@end

// Records the calls to a send data completion. Read it after draining the queue the completion is
// called on.
@interface GNSSendCompletionRecorder : NSObject
@property(nonatomic) int count;
@property(nonatomic) NSError *error;
// Signaled on the first call.
@property(nonatomic, readonly) dispatch_semaphore_t called;
@property(nonatomic, readonly) GNSErrorHandler completion;
@end

@implementation GNSSendCompletionRecorder

- (instancetype)init {
  self = [super init];
  if (self) {
    _called = dispatch_semaphore_create(0);
  }
  return self;
}

- (GNSErrorHandler)completion {
  return ^(NSError *error) {
    self.count++;
    self.error = error;
    if (self.count == 1) {
      dispatch_semaphore_signal(self.called);
    }
  };
}

@end

@interface GNSPeripheralServiceManagerTest : XCTestCase
@end

@implementation GNSPeripheralServiceManagerTest {
  // Send data tests: both managers run on `_queue`.
  dispatch_queue_t _queue;
  GNSTestUpdateValuePeripheralManager *_peripheralManager;
  GNSPeripheralServiceManager *_peripheralServiceManager;
  NSMutableArray<GNSSocket *> *_sockets;
}

- (void)testInit {
  CBUUID *serviceUUID = [CBUUID UUIDWithString:@"3C672799-2B3F-4D93-9E57-29D5C5B01092"];
  GNSPeripheralServiceManager *peripheralServiceManager =
      [[GNSPeripheralServiceManager alloc] initWithBleServiceUUID:serviceUUID
                                         addPairingCharacteristic:NO
                                        shouldAcceptSocketHandler:^BOOL(GNSSocket *socket) {
                                          return YES;
                                        }];
  XCTAssertNotNil(peripheralServiceManager);
  XCTAssertEqualObjects(peripheralServiceManager.serviceUUID, serviceUUID);
  XCTAssertTrue(peripheralServiceManager.isAdvertising);
  XCTAssertEqual(peripheralServiceManager.cbServiceState, GNSBluetoothServiceStateNotAdded);
}

- (void)testInitUnavailable {
  GNSPeripheralServiceManager *manager = [GNSPeripheralServiceManager alloc];
  SEL initSelector = NSSelectorFromString(@"init");
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
  XCTAssertThrows([manager performSelector:initSelector]);
#pragma clang diagnostic pop
}

- (void)testShouldAcceptSocketHandler {
  GNSShouldAcceptSocketHandler handler = ^BOOL(GNSSocket *socket) {
    return YES;
  };
  CBUUID *serviceUUID = [CBUUID UUIDWithString:@"3C672799-2B3F-4D93-9E57-29D5C5B01092"];
  GNSPeripheralServiceManager *peripheralServiceManager =
      [[GNSPeripheralServiceManager alloc] initWithBleServiceUUID:serviceUUID
                                         addPairingCharacteristic:NO
                                        shouldAcceptSocketHandler:handler];
  XCTAssertEqual(peripheralServiceManager.shouldAcceptSocketHandler, handler);
}

- (void)testSimpleGetters {
  CBUUID *serviceUUID = [CBUUID UUIDWithString:@"3C672799-2B3F-4D93-9E57-29D5C5B01092"];
  GNSPeripheralServiceManager *peripheralServiceManager =
      [[GNSPeripheralServiceManager alloc] initWithBleServiceUUID:serviceUUID
                                         addPairingCharacteristic:YES
                                        shouldAcceptSocketHandler:^BOOL(GNSSocket *socket) {
                                          return YES;
                                        }];

  GNSFakePeripheralManager *cbPeripheralManager = [[GNSFakePeripheralManager alloc] init];
  GNSPeripheralManager *peripheralManager = [[GNSPeripheralManager alloc]
      initWithPeripheralManager:(CBPeripheralManager *)cbPeripheralManager];
  GNSErrorHandler completion = ^(NSError *error) {
  };
  [peripheralServiceManager addedToPeripheralManager:peripheralManager
                           bleServiceAddedCompletion:completion];
  XCTAssertEqual(peripheralServiceManager.peripheralManager, peripheralManager);
  XCTAssertEqual(peripheralServiceManager.bleServiceAddedCompletion, completion);

  [peripheralServiceManager willAddCBService];
  XCTAssertNotNil(peripheralServiceManager.weaveOutgoingCharacteristic);
  XCTAssertNotNil(peripheralServiceManager.pairingCharacteristic);

  GNSPeripheralServiceManager *peripheralServiceManagerNoPairing =
      [[GNSPeripheralServiceManager alloc] initWithBleServiceUUID:serviceUUID
                                         addPairingCharacteristic:NO
                                        shouldAcceptSocketHandler:^BOOL(GNSSocket *socket) {
                                          return YES;
                                        }];
  [peripheralServiceManagerNoPairing willAddCBService];
  XCTAssertNil(peripheralServiceManagerNoPairing.pairingCharacteristic);
}

- (void)testAddedToPeripheralManagerTwiceAsserts {
  CBUUID *serviceUUID = [CBUUID UUIDWithString:@"3C672799-2B3F-4D93-9E57-29D5C5B01092"];
  GNSPeripheralServiceManager *peripheralServiceManager =
      [[GNSPeripheralServiceManager alloc] initWithBleServiceUUID:serviceUUID
                                         addPairingCharacteristic:NO
                                        shouldAcceptSocketHandler:^BOOL(GNSSocket *socket) {
                                          return YES;
                                        }];
  GNSFakePeripheralManager *cbPeripheralManager = [[GNSFakePeripheralManager alloc] init];
  GNSPeripheralManager *peripheralManager = [[GNSPeripheralManager alloc]
      initWithPeripheralManager:(CBPeripheralManager *)cbPeripheralManager];
  [peripheralServiceManager addedToPeripheralManager:peripheralManager
                           bleServiceAddedCompletion:nil];
  XCTAssertThrows([peripheralServiceManager addedToPeripheralManager:peripheralManager
                                           bleServiceAddedCompletion:nil]);
}

- (void)testCanProcessReadRequest {
  CBUUID *serviceUUID = [CBUUID UUIDWithString:@"3C672799-2B3F-4D93-9E57-29D5C5B01092"];
  GNSPeripheralServiceManager *peripheralServiceManager =
      [[GNSPeripheralServiceManager alloc] initWithBleServiceUUID:serviceUUID
                                         addPairingCharacteristic:YES
                                        shouldAcceptSocketHandler:^BOOL(GNSSocket *socket) {
                                          return YES;
                                        }];
  [peripheralServiceManager willAddCBService];

  GNSFakeCBATTRequest *request = [[GNSFakeCBATTRequest alloc] init];

  request.characteristic = peripheralServiceManager.weaveIncomingCharacteristic;
  XCTAssertEqual([peripheralServiceManager canProcessReadRequest:(CBATTRequest *)request],
                 CBATTErrorReadNotPermitted);

  request.characteristic = peripheralServiceManager.weaveOutgoingCharacteristic;
  XCTAssertEqual([peripheralServiceManager canProcessReadRequest:(CBATTRequest *)request],
                 CBATTErrorReadNotPermitted);

  request.characteristic = peripheralServiceManager.pairingCharacteristic;
  XCTAssertEqual([peripheralServiceManager canProcessReadRequest:(CBATTRequest *)request],
                 CBATTErrorSuccess);

  CBMutableCharacteristic *unknownChar = [[CBMutableCharacteristic alloc]
      initWithType:[CBUUID UUIDWithString:@"CCCCCCCC-CCCC-CCCC-CCCC-CCCCCCCCCCCC"]
        properties:CBCharacteristicPropertyRead
             value:nil
       permissions:CBAttributePermissionsReadable];
  request.characteristic = unknownChar;
  XCTAssertEqual([peripheralServiceManager canProcessReadRequest:(CBATTRequest *)request],
                 CBATTErrorAttributeNotFound);
}

- (void)testProcessReadRequest {
  CBUUID *serviceUUID = [CBUUID UUIDWithString:@"3C672799-2B3F-4D93-9E57-29D5C5B01092"];
  GNSPeripheralServiceManager *peripheralServiceManager =
      [[GNSPeripheralServiceManager alloc] initWithBleServiceUUID:serviceUUID
                                         addPairingCharacteristic:YES
                                        shouldAcceptSocketHandler:^BOOL(GNSSocket *socket) {
                                          return YES;
                                        }];
  [peripheralServiceManager willAddCBService];

  GNSFakeCBATTRequest *request = [[GNSFakeCBATTRequest alloc] init];

  // Test with pairing characteristic.
  request.characteristic = peripheralServiceManager.pairingCharacteristic;
  [peripheralServiceManager processReadRequest:(CBATTRequest *)request];
  XCTAssertEqualObjects(request.value, [NSData data]);

  // Test with non-pairing characteristic - should assert.
  request.characteristic = peripheralServiceManager.weaveIncomingCharacteristic;
  XCTAssertThrows([peripheralServiceManager processReadRequest:(CBATTRequest *)request]);
}

- (void)testCanProcessWriteRequest {
  CBUUID *serviceUUID = [CBUUID UUIDWithString:@"3C672799-2B3F-4D93-9E57-29D5C5B01092"];
  GNSPeripheralServiceManager *peripheralServiceManager =
      [[GNSPeripheralServiceManager alloc] initWithBleServiceUUID:serviceUUID
                                         addPairingCharacteristic:YES
                                        shouldAcceptSocketHandler:^BOOL(GNSSocket *socket) {
                                          return YES;
                                        }];
  [peripheralServiceManager willAddCBService];

  GNSFakeCBATTRequest *request = [[GNSFakeCBATTRequest alloc] init];

  request.characteristic = peripheralServiceManager.weaveIncomingCharacteristic;
  XCTAssertEqual([peripheralServiceManager canProcessWriteRequest:(CBATTRequest *)request],
                 CBATTErrorSuccess);

  request.characteristic = peripheralServiceManager.weaveOutgoingCharacteristic;
  XCTAssertEqual([peripheralServiceManager canProcessWriteRequest:(CBATTRequest *)request],
                 CBATTErrorWriteNotPermitted);

  request.characteristic = peripheralServiceManager.pairingCharacteristic;
  XCTAssertEqual([peripheralServiceManager canProcessWriteRequest:(CBATTRequest *)request],
                 CBATTErrorAttributeNotFound);

  CBMutableCharacteristic *unknownChar = [[CBMutableCharacteristic alloc]
      initWithType:[CBUUID UUIDWithString:@"CCCCCCCC-CCCC-CCCC-CCCC-CCCCCCCCCCCC"]
        properties:CBCharacteristicPropertyWrite
             value:nil
       permissions:CBAttributePermissionsWriteable];
  request.characteristic = unknownChar;
  XCTAssertEqual([peripheralServiceManager canProcessWriteRequest:(CBATTRequest *)request],
                 CBATTErrorAttributeNotFound);
}

- (void)testProcessEmptyData {
  GNSPeripheralServiceManager *peripheralServiceManager = [[GNSPeripheralServiceManager alloc]
         initWithBleServiceUUID:[CBUUID UUIDWithString:@"AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA"]
       addPairingCharacteristic:NO
      shouldAcceptSocketHandler:^BOOL(GNSSocket *socket) {
        return YES;
      }];
  [peripheralServiceManager willAddCBService];
  GNSFakeCBATTRequest *request = [[GNSFakeCBATTRequest alloc] init];
  request.characteristic = peripheralServiceManager.weaveIncomingCharacteristic;
  request.value = [NSData data];
  id mockManager = OCMPartialMock(peripheralServiceManager);
  OCMExpect([mockManager handleWeaveError:GNSErrorParsingWeavePacket socket:[OCMArg any]]);
  [peripheralServiceManager processWriteRequest:(CBATTRequest *)request];
  OCMVerifyAll(mockManager);
}

#pragma mark - Characteristics

- (void)testCharacteristicsWithPairing {
  CBUUID *serviceUUID = [CBUUID UUIDWithString:@"BBBBBBBB-BBBB-BBBB-BBBB-BBBBBBBBBBBB"];
  GNSPeripheralServiceManager *peripheralServiceManager =
      [[GNSPeripheralServiceManager alloc] initWithBleServiceUUID:serviceUUID
                                         addPairingCharacteristic:YES
                                        shouldAcceptSocketHandler:^BOOL(GNSSocket *socket) {
                                          return YES;
                                        }];
  [peripheralServiceManager willAddCBService];
  [peripheralServiceManager didAddCBServiceWithError:nil];

  XCTAssertEqual(peripheralServiceManager.cbServiceState, GNSBluetoothServiceStateAdded);
  CBMutableService *service = peripheralServiceManager.cbService;
  XCTAssertNotNil(service);
  XCTAssertEqualObjects(service.UUID, serviceUUID);
  XCTAssertTrue(service.isPrimary);
  XCTAssertEqual(service.characteristics.count, 3);

  CBMutableCharacteristic *incoming = (CBMutableCharacteristic *)service.characteristics[0];
  XCTAssertEqualObjects(incoming.UUID.UUIDString, @"00000100-0004-1000-8000-001A11000101");
  XCTAssertEqual(incoming.properties, CBCharacteristicPropertyWrite);
  XCTAssertEqual(incoming.permissions, CBAttributePermissionsWriteable);

  CBMutableCharacteristic *outgoing = (CBMutableCharacteristic *)service.characteristics[1];
  XCTAssertEqualObjects(outgoing.UUID.UUIDString, @"00000100-0004-1000-8000-001A11000102");
  XCTAssertEqual(outgoing.properties, CBCharacteristicPropertyIndicate);
  XCTAssertEqual(outgoing.permissions, CBAttributePermissionsReadable);

  CBMutableCharacteristic *pairing = (CBMutableCharacteristic *)service.characteristics[2];
  XCTAssertEqualObjects(pairing.UUID.UUIDString, @"17836FBD-8C6A-4B81-83CE-8560629E834B");
  XCTAssertEqual(pairing.properties, CBCharacteristicPropertyRead);
  XCTAssertEqual(pairing.permissions, CBAttributePermissionsReadEncryptionRequired);
}

- (void)testCharacteristicsWithoutPairing {
  CBUUID *serviceUUID = [CBUUID UUIDWithString:@"AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA"];
  GNSPeripheralServiceManager *peripheralServiceManager =
      [[GNSPeripheralServiceManager alloc] initWithBleServiceUUID:serviceUUID
                                         addPairingCharacteristic:NO
                                        shouldAcceptSocketHandler:^BOOL(GNSSocket *socket) {
                                          return YES;
                                        }];
  [peripheralServiceManager willAddCBService];
  [peripheralServiceManager didAddCBServiceWithError:nil];

  XCTAssertEqual(peripheralServiceManager.cbServiceState, GNSBluetoothServiceStateAdded);
  CBMutableService *service = peripheralServiceManager.cbService;
  XCTAssertNotNil(service);
  XCTAssertEqualObjects(service.UUID, serviceUUID);
  XCTAssertTrue(service.isPrimary);
  XCTAssertEqual(service.characteristics.count, 2);

  CBMutableCharacteristic *incoming = (CBMutableCharacteristic *)service.characteristics[0];
  XCTAssertEqualObjects(incoming.UUID.UUIDString, @"00000100-0004-1000-8000-001A11000101");
  XCTAssertEqual(incoming.properties, CBCharacteristicPropertyWrite);
  XCTAssertEqual(incoming.permissions, CBAttributePermissionsWriteable);

  CBMutableCharacteristic *outgoing = (CBMutableCharacteristic *)service.characteristics[1];
  XCTAssertEqualObjects(outgoing.UUID.UUIDString, @"00000100-0004-1000-8000-001A11000102");
  XCTAssertEqual(outgoing.properties, CBCharacteristicPropertyIndicate);
  XCTAssertEqual(outgoing.permissions, CBAttributePermissionsReadable);
}

- (void)testOutgoingCharacteristic {
  CBUUID *serviceUUID = [CBUUID UUIDWithString:@"AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA"];
  GNSPeripheralServiceManager *peripheralServiceManager =
      [[GNSPeripheralServiceManager alloc] initWithBleServiceUUID:serviceUUID
                                         addPairingCharacteristic:NO
                                        shouldAcceptSocketHandler:^BOOL(GNSSocket *socket) {
                                          return YES;
                                        }];
  [peripheralServiceManager willAddCBService];
  CBMutableCharacteristic *outgoing = peripheralServiceManager.weaveOutgoingCharacteristic;
  XCTAssertEqualObjects(outgoing.UUID.UUIDString, @"00000100-0004-1000-8000-001A11000102");
  XCTAssertEqual(outgoing.properties, CBCharacteristicPropertyIndicate);
  XCTAssertEqual(outgoing.permissions, CBAttributePermissionsReadable);
}

- (void)testIncomingCharacteristic {
  CBUUID *serviceUUID = [CBUUID UUIDWithString:@"AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA"];
  GNSPeripheralServiceManager *peripheralServiceManager =
      [[GNSPeripheralServiceManager alloc] initWithBleServiceUUID:serviceUUID
                                         addPairingCharacteristic:NO
                                        shouldAcceptSocketHandler:^BOOL(GNSSocket *socket) {
                                          return YES;
                                        }];
  [peripheralServiceManager willAddCBService];
  CBMutableCharacteristic *incoming = peripheralServiceManager.weaveIncomingCharacteristic;
  XCTAssertEqualObjects(incoming.UUID.UUIDString, @"00000100-0004-1000-8000-001A11000101");
  XCTAssertEqual(incoming.properties, CBCharacteristicPropertyWrite);
  XCTAssertEqual(incoming.permissions, CBAttributePermissionsWriteable);
}

#pragma mark - Socket connection

- (void)testSocketConnectionAccepted {
  __block BOOL socketHandlerCalled = NO;
  __block GNSSocket *strongSocket = nil;
  GNSPeripheralServiceManager *peripheralServiceManager = [[GNSPeripheralServiceManager alloc]
         initWithBleServiceUUID:[CBUUID UUIDWithString:@"AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA"]
       addPairingCharacteristic:NO
      shouldAcceptSocketHandler:^BOOL(GNSSocket *socket) {
        socketHandlerCalled = YES;
        strongSocket = socket;
        return YES;
      }];
  [peripheralServiceManager willAddCBService];
  [peripheralServiceManager didAddCBServiceWithError:nil];

  GNCFakeCBCentral *central = [[GNCFakeCBCentral alloc] initWithIdentifier:[NSUUID UUID]
                                                  maximumUpdateValueLength:kPacketSize];
  GNSFakeCBATTRequest *request = [[GNSFakeCBATTRequest alloc] init];
  request.central = (CBCentral *)central;
  request.characteristic = peripheralServiceManager.weaveIncomingCharacteristic;
  GNSWeaveConnectionRequestPacket *packet =
      [[GNSWeaveConnectionRequestPacket alloc] initWithMinVersion:1
                                                       maxVersion:1
                                                    maxPacketSize:0
                                                             data:nil];
  request.value = [packet serialize];
  [peripheralServiceManager processWriteRequest:(CBATTRequest *)request];

  XCTAssertTrue(socketHandlerCalled);
  XCTAssertNotNil(strongSocket);
}

- (void)testSocketConnectionRejected {
  __block BOOL socketHandlerCalled = NO;
  GNSPeripheralServiceManager *peripheralServiceManager = [[GNSPeripheralServiceManager alloc]
         initWithBleServiceUUID:[CBUUID UUIDWithString:@"AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA"]
       addPairingCharacteristic:NO
      shouldAcceptSocketHandler:^BOOL(GNSSocket *socket) {
        socketHandlerCalled = YES;
        return NO;
      }];
  [peripheralServiceManager willAddCBService];
  [peripheralServiceManager didAddCBServiceWithError:nil];

  GNCFakeCBCentral *central = [[GNCFakeCBCentral alloc] initWithIdentifier:[NSUUID UUID]
                                                  maximumUpdateValueLength:kPacketSize];
  GNSFakeCBATTRequest *request = [[GNSFakeCBATTRequest alloc] init];
  request.central = (CBCentral *)central;
  request.characteristic = peripheralServiceManager.weaveIncomingCharacteristic;
  GNSWeaveConnectionRequestPacket *packet =
      [[GNSWeaveConnectionRequestPacket alloc] initWithMinVersion:1
                                                       maxVersion:1
                                                    maxPacketSize:0
                                                             data:nil];
  request.value = [packet serialize];
  [peripheralServiceManager processWriteRequest:(CBATTRequest *)request];

  XCTAssertTrue(socketHandlerCalled);
}

#pragma mark - Socket receive data

- (void)testHandleDataPacket {
  GNSFakeSocketDelegate *delegate = [[GNSFakeSocketDelegate alloc] init];
  __block GNSSocket *strongSocket = nil;
  GNSPeripheralServiceManager *peripheralServiceManager = [[GNSPeripheralServiceManager alloc]
         initWithBleServiceUUID:[CBUUID UUIDWithString:@"AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA"]
       addPairingCharacteristic:NO
      shouldAcceptSocketHandler:^BOOL(GNSSocket *socket) {
        strongSocket = socket;
        strongSocket.delegate = delegate;
        return YES;
      }];

  GNSFakePeripheralManager *cbPeripheralManager = [[GNSFakePeripheralManager alloc] init];
  GNSPeripheralManager *peripheralManager = [[GNSPeripheralManager alloc]
      initWithPeripheralManager:(CBPeripheralManager *)cbPeripheralManager];
  [peripheralServiceManager addedToPeripheralManager:peripheralManager
                           bleServiceAddedCompletion:nil];

  [peripheralServiceManager willAddCBService];
  [peripheralServiceManager didAddCBServiceWithError:nil];

  GNCFakeCBCentral *central = [[GNCFakeCBCentral alloc] initWithIdentifier:[NSUUID UUID]
                                                  maximumUpdateValueLength:kPacketSize];
  GNSFakeCBATTRequest *request = [[GNSFakeCBATTRequest alloc] init];
  request.central = (CBCentral *)central;
  request.characteristic = peripheralServiceManager.weaveIncomingCharacteristic;
  GNSWeaveConnectionRequestPacket *connPacket =
      [[GNSWeaveConnectionRequestPacket alloc] initWithMinVersion:1
                                                       maxVersion:1
                                                    maxPacketSize:0
                                                             data:nil];
  request.value = [connPacket serialize];
  [peripheralServiceManager processWriteRequest:(CBATTRequest *)request];
  id mockSocket = OCMPartialMock(strongSocket);
  OCMExpect([mockSocket didReceiveIncomingWeaveDataPacket:[OCMArg any]]);

  GNSWeaveDataPacket *dataPacket = [[GNSWeaveDataPacket alloc] initWithPacketCounter:1
                                                                         firstPacket:NO
                                                                          lastPacket:YES
                                                                                data:[NSData data]];
  [peripheralServiceManager handleDataPacket:dataPacket context:request];

  OCMVerifyAll(mockSocket);
}

- (void)testHandleDataPacketWhenWaitingForIncomingData {
  GNSFakeSocketDelegate *delegate = [[GNSFakeSocketDelegate alloc] init];
  __block GNSSocket *strongSocket = nil;
  GNSPeripheralServiceManager *peripheralServiceManager = [[GNSPeripheralServiceManager alloc]
         initWithBleServiceUUID:[CBUUID UUIDWithString:@"AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA"]
       addPairingCharacteristic:NO
      shouldAcceptSocketHandler:^BOOL(GNSSocket *socket) {
        strongSocket = socket;
        strongSocket.delegate = delegate;
        return YES;
      }];

  GNSFakePeripheralManager *cbPeripheralManager = [[GNSFakePeripheralManager alloc] init];
  GNSPeripheralManager *peripheralManager = [[GNSPeripheralManager alloc]
      initWithPeripheralManager:(CBPeripheralManager *)cbPeripheralManager];
  [peripheralServiceManager addedToPeripheralManager:peripheralManager
                           bleServiceAddedCompletion:nil];

  [peripheralServiceManager willAddCBService];
  [peripheralServiceManager didAddCBServiceWithError:nil];

  GNCFakeCBCentral *central = [[GNCFakeCBCentral alloc] initWithIdentifier:[NSUUID UUID]
                                                  maximumUpdateValueLength:kPacketSize];
  GNSFakeCBATTRequest *request = [[GNSFakeCBATTRequest alloc] init];
  request.central = (CBCentral *)central;
  request.characteristic = peripheralServiceManager.weaveIncomingCharacteristic;
  GNSWeaveConnectionRequestPacket *connPacket =
      [[GNSWeaveConnectionRequestPacket alloc] initWithMinVersion:1
                                                       maxVersion:1
                                                    maxPacketSize:0
                                                             data:nil];
  request.value = [connPacket serialize];
  [peripheralServiceManager processWriteRequest:(CBATTRequest *)request];

  id mockSocket = OCMPartialMock(strongSocket);
  OCMStub([mockSocket waitingForIncomingData]).andReturn(YES);
  id mockManager = OCMPartialMock(peripheralServiceManager);
  OCMExpect([mockManager handleWeaveError:GNSErrorWeaveDataTransferInProgress socket:strongSocket]);

  GNSWeaveDataPacket *dataPacket = [[GNSWeaveDataPacket alloc] initWithPacketCounter:1
                                                                         firstPacket:YES
                                                                          lastPacket:YES
                                                                                data:[NSData data]];
  [peripheralServiceManager handleDataPacket:dataPacket context:request];

  OCMVerifyAll(mockManager);
}

- (void)testHandleConnectionConfirmPacket {
  GNSPeripheralServiceManager *peripheralServiceManager = [[GNSPeripheralServiceManager alloc]
         initWithBleServiceUUID:[CBUUID UUIDWithString:@"AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA"]
       addPairingCharacteristic:NO
      shouldAcceptSocketHandler:^BOOL(GNSSocket *socket) {
        return YES;
      }];
  id mockManager = OCMPartialMock(peripheralServiceManager);
  OCMExpect([mockManager handleWeaveError:GNSErrorUnexpectedWeaveControlPacket
                                   socket:[OCMArg any]]);
  GNSWeaveConnectionConfirmPacket *packet =
      [[GNSWeaveConnectionConfirmPacket alloc] initWithVersion:1 packetSize:kPacketSize data:nil];
  GNCFakeCBCentral *central = [[GNCFakeCBCentral alloc] initWithIdentifier:[NSUUID UUID]
                                                  maximumUpdateValueLength:kPacketSize];
  GNSFakeCBATTRequest *request = [[GNSFakeCBATTRequest alloc] init];
  request.central = (CBCentral *)central;
  [peripheralServiceManager handleConnectionConfirmPacket:packet context:request];
  OCMVerifyAll(mockManager);
}

- (void)testHandleErrorPacket {
  GNSPeripheralServiceManager *peripheralServiceManager = [[GNSPeripheralServiceManager alloc]
         initWithBleServiceUUID:[CBUUID UUIDWithString:@"AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA"]
       addPairingCharacteristic:NO
      shouldAcceptSocketHandler:^BOOL(GNSSocket *socket) {
        return YES;
      }];
  id mockManager = OCMPartialMock(peripheralServiceManager);
  OCMExpect([mockManager handleWeaveError:GNSErrorWeaveErrorPacketReceived socket:[OCMArg any]]);
  GNSWeaveErrorPacket *packet = [[GNSWeaveErrorPacket alloc] initWithPacketCounter:0];
  GNCFakeCBCentral *central = [[GNCFakeCBCentral alloc] initWithIdentifier:[NSUUID UUID]
                                                  maximumUpdateValueLength:kPacketSize];
  GNSFakeCBATTRequest *request = [[GNSFakeCBATTRequest alloc] init];
  request.central = (CBCentral *)central;
  [peripheralServiceManager handleErrorPacket:packet context:request];
  OCMVerifyAll(mockManager);
}

- (void)testHandleWeaveErrorWithNilSocket {
  GNSPeripheralServiceManager *peripheralServiceManager = [[GNSPeripheralServiceManager alloc]
         initWithBleServiceUUID:[CBUUID UUIDWithString:@"AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA"]
       addPairingCharacteristic:NO
      shouldAcceptSocketHandler:^BOOL(GNSSocket *socket) {
        return YES;
      }];
  XCTAssertNoThrow([peripheralServiceManager handleWeaveError:GNSErrorParsingWeavePacket
                                                       socket:nil]);
}

- (void)testHandleWeaveErrorWithErrorPacketReceived {
  GNSFakeSocketDelegate *delegate = [[GNSFakeSocketDelegate alloc] init];

  __block GNSSocket *strongSocket = nil;
  GNSPeripheralServiceManager *peripheralServiceManager = [[GNSPeripheralServiceManager alloc]
         initWithBleServiceUUID:[CBUUID UUIDWithString:@"AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA"]
       addPairingCharacteristic:NO
      shouldAcceptSocketHandler:^BOOL(GNSSocket *socket) {
        strongSocket = socket;
        strongSocket.delegate = delegate;
        return YES;
      }];

  GNSFakePeripheralManager *cbPeripheralManager = [[GNSFakePeripheralManager alloc] init];
  GNSPeripheralManager *peripheralManager = [[GNSPeripheralManager alloc]
      initWithPeripheralManager:(CBPeripheralManager *)cbPeripheralManager];
  [peripheralServiceManager addedToPeripheralManager:peripheralManager
                           bleServiceAddedCompletion:nil];

  [peripheralServiceManager willAddCBService];
  [peripheralServiceManager didAddCBServiceWithError:nil];

  GNCFakeCBCentral *central = [[GNCFakeCBCentral alloc] initWithIdentifier:[NSUUID UUID]
                                                  maximumUpdateValueLength:kPacketSize];
  GNSFakeCBATTRequest *request = [[GNSFakeCBATTRequest alloc] init];
  request.central = (CBCentral *)central;
  request.characteristic = peripheralServiceManager.weaveIncomingCharacteristic;
  GNSWeaveConnectionRequestPacket *packet =
      [[GNSWeaveConnectionRequestPacket alloc] initWithMinVersion:1
                                                       maxVersion:1
                                                    maxPacketSize:0
                                                             data:nil];
  request.value = [packet serialize];
  [peripheralServiceManager processWriteRequest:(CBATTRequest *)request];

  XCTAssertNotNil(strongSocket);

  delegate.disconnectExpectation = [self expectationWithDescription:@"Socket disconnected"];
  [peripheralServiceManager handleWeaveError:GNSErrorWeaveErrorPacketReceived socket:strongSocket];
  [self waitForExpectationsWithTimeout:2.0 handler:nil];
}

- (void)testHandleWeaveErrorWithOtherError {
  GNSFakeSocketDelegate *delegate = [[GNSFakeSocketDelegate alloc] init];

  __block GNSSocket *strongSocket = nil;
  GNSPeripheralServiceManager *peripheralServiceManager = [[GNSPeripheralServiceManager alloc]
         initWithBleServiceUUID:[CBUUID UUIDWithString:@"AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA"]
       addPairingCharacteristic:NO
      shouldAcceptSocketHandler:^BOOL(GNSSocket *socket) {
        strongSocket = socket;
        strongSocket.delegate = delegate;
        return YES;
      }];

  GNSFakePeripheralManager *cbPeripheralManager = [[GNSFakePeripheralManager alloc] init];
  GNSPeripheralManager *peripheralManager = [[GNSPeripheralManager alloc]
      initWithPeripheralManager:(CBPeripheralManager *)cbPeripheralManager];
  [peripheralServiceManager addedToPeripheralManager:peripheralManager
                           bleServiceAddedCompletion:nil];

  [peripheralServiceManager willAddCBService];
  [peripheralServiceManager didAddCBServiceWithError:nil];

  GNCFakeCBCentral *central = [[GNCFakeCBCentral alloc] initWithIdentifier:[NSUUID UUID]
                                                  maximumUpdateValueLength:kPacketSize];
  GNSFakeCBATTRequest *request = [[GNSFakeCBATTRequest alloc] init];
  request.central = (CBCentral *)central;
  request.characteristic = peripheralServiceManager.weaveIncomingCharacteristic;
  GNSWeaveConnectionRequestPacket *packet =
      [[GNSWeaveConnectionRequestPacket alloc] initWithMinVersion:1
                                                       maxVersion:1
                                                    maxPacketSize:0
                                                             data:nil];
  request.value = [packet serialize];
  [peripheralServiceManager processWriteRequest:(CBATTRequest *)request];

  XCTAssertNotNil(strongSocket);

  delegate.disconnectExpectation = [self expectationWithDescription:@"Socket disconnected"];
  [peripheralServiceManager handleWeaveError:GNSErrorParsingWeavePacket socket:strongSocket];
  [self waitForExpectationsWithTimeout:2.0 handler:nil];
}

#pragma mark - Socket disconnect

- (void)testUnsubscribeToDisconnect {
  GNSFakeSocketDelegate *delegate = [[GNSFakeSocketDelegate alloc] init];
  __block GNSSocket *strongSocket = nil;
  GNSPeripheralServiceManager *peripheralServiceManager = [[GNSPeripheralServiceManager alloc]
         initWithBleServiceUUID:[CBUUID UUIDWithString:@"AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA"]
       addPairingCharacteristic:NO
      shouldAcceptSocketHandler:^BOOL(GNSSocket *socket) {
        strongSocket = socket;
        strongSocket.delegate = delegate;
        return YES;
      }];

  GNSFakePeripheralManager *cbPeripheralManager = [[GNSFakePeripheralManager alloc] init];
  GNSPeripheralManager *peripheralManager = [[GNSPeripheralManager alloc]
      initWithPeripheralManager:(CBPeripheralManager *)cbPeripheralManager];
  [peripheralServiceManager addedToPeripheralManager:peripheralManager
                           bleServiceAddedCompletion:nil];

  [peripheralServiceManager willAddCBService];
  [peripheralServiceManager didAddCBServiceWithError:nil];

  GNCFakeCBCentral *central = [[GNCFakeCBCentral alloc] initWithIdentifier:[NSUUID UUID]
                                                  maximumUpdateValueLength:kPacketSize];
  GNSFakeCBATTRequest *request = [[GNSFakeCBATTRequest alloc] init];
  request.central = (CBCentral *)central;
  request.characteristic = peripheralServiceManager.weaveIncomingCharacteristic;
  GNSWeaveConnectionRequestPacket *packet =
      [[GNSWeaveConnectionRequestPacket alloc] initWithMinVersion:1
                                                       maxVersion:1
                                                    maxPacketSize:0
                                                             data:nil];
  request.value = [packet serialize];
  [peripheralServiceManager processWriteRequest:(CBATTRequest *)request];

  XCTAssertNotNil(strongSocket);

  delegate.disconnectExpectation = [self expectationWithDescription:@"Socket disconnected"];
  [peripheralServiceManager central:(CBCentral *)central
      didUnsubscribeFromCharacteristic:peripheralServiceManager.weaveOutgoingCharacteristic];
  [self waitForExpectationsWithTimeout:2.0 handler:nil];
}

- (void)testDisconnectSocket_notConnected {
  GNSPeripheralServiceManager *peripheralServiceManager = [[GNSPeripheralServiceManager alloc]
         initWithBleServiceUUID:[CBUUID UUIDWithString:@"AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA"]
       addPairingCharacteristic:NO
      shouldAcceptSocketHandler:^BOOL(GNSSocket *socket) {
        return YES;
      }];
  id partialMockManager = OCMPartialMock(peripheralServiceManager);
  OCMReject([partialMockManager sendPacket:[OCMArg any]
                                  toSocket:[OCMArg any]
                                completion:[OCMArg any]]);

  GNCFakeCBCentral *central = [[GNCFakeCBCentral alloc] initWithIdentifier:[NSUUID UUID]
                                                  maximumUpdateValueLength:kPacketSize];
  GNSSocket *socket = [[GNSSocket alloc] initWithOwner:peripheralServiceManager
                                           centralPeer:(CBCentral *)central
                                                 queue:dispatch_get_main_queue()];
  [peripheralServiceManager disconnectSocket:socket];
  OCMVerifyAll(partialMockManager);
}

- (void)testDisconnectSocket_connected {
  GNSPeripheralServiceManager *peripheralServiceManager = [[GNSPeripheralServiceManager alloc]
         initWithBleServiceUUID:[CBUUID UUIDWithString:@"AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA"]
       addPairingCharacteristic:NO
      shouldAcceptSocketHandler:^BOOL(GNSSocket *socket) {
        return YES;
      }];
  id mockManager = OCMPartialMock(peripheralServiceManager);
  GNCFakeCBCentral *central = [[GNCFakeCBCentral alloc] initWithIdentifier:[NSUUID UUID]
                                                  maximumUpdateValueLength:kPacketSize];
  GNSSocket *socket = [[GNSSocket alloc] initWithOwner:peripheralServiceManager
                                           centralPeer:(CBCentral *)central
                                                 queue:dispatch_get_main_queue()];
  [socket didConnect];
  OCMExpect([mockManager sendPacket:[OCMArg any] toSocket:socket completion:[OCMArg any]]);
  [peripheralServiceManager disconnectSocket:socket];
  OCMVerifyAll(mockManager);
}

- (void)testDisconnectWithErrorToSendDisconnectPacket {
  GNSFakeSocketDelegate *delegate = [[GNSFakeSocketDelegate alloc] init];
  __block GNSSocket *strongSocket = nil;
  GNSPeripheralServiceManager *peripheralServiceManager = [[GNSPeripheralServiceManager alloc]
         initWithBleServiceUUID:[CBUUID UUIDWithString:@"AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA"]
       addPairingCharacteristic:NO
      shouldAcceptSocketHandler:^BOOL(GNSSocket *socket) {
        strongSocket = socket;
        strongSocket.delegate = delegate;
        return YES;
      }];

  GNSFakePeripheralManager *cbPeripheralManager = [[GNSFakePeripheralManager alloc] init];
  GNSPeripheralManager *peripheralManager = [[GNSPeripheralManager alloc]
      initWithPeripheralManager:(CBPeripheralManager *)cbPeripheralManager];
  [peripheralServiceManager addedToPeripheralManager:peripheralManager
                           bleServiceAddedCompletion:nil];

  [peripheralServiceManager willAddCBService];
  [peripheralServiceManager didAddCBServiceWithError:nil];

  GNCFakeCBCentral *central = [[GNCFakeCBCentral alloc] initWithIdentifier:[NSUUID UUID]
                                                  maximumUpdateValueLength:kPacketSize];
  GNSFakeCBATTRequest *request = [[GNSFakeCBATTRequest alloc] init];
  request.central = (CBCentral *)central;
  request.characteristic = peripheralServiceManager.weaveIncomingCharacteristic;
  GNSWeaveConnectionRequestPacket *packet =
      [[GNSWeaveConnectionRequestPacket alloc] initWithMinVersion:1
                                                       maxVersion:1
                                                    maxPacketSize:0
                                                             data:nil];
  request.value = [packet serialize];
  [peripheralServiceManager processWriteRequest:(CBATTRequest *)request];

  XCTAssertNotNil(strongSocket);
  [strongSocket didConnect];

  id mockManager = OCMPartialMock(peripheralServiceManager);
  OCMStub([mockManager sendPacket:[OCMArg any] toSocket:strongSocket completion:[OCMArg any]])
      .andDo(^(NSInvocation *invocation) {
        __unsafe_unretained GNSSocket *socket;
        [invocation getArgument:&socket atIndex:3];
        [peripheralServiceManager handleWeaveError:GNSErrorWeaveErrorPacketReceived socket:socket];
      });

  delegate.disconnectExpectation = [self expectationWithDescription:@"Socket disconnected"];
  [peripheralServiceManager disconnectSocket:strongSocket];
  [self waitForExpectationsWithTimeout:2.0 handler:nil];
  OCMVerifyAll(mockManager);
}

- (void)testSubscribeToOutgoingCharacteristic {
  GNSPeripheralServiceManager *peripheralServiceManager = [[GNSPeripheralServiceManager alloc]
         initWithBleServiceUUID:[CBUUID UUIDWithString:@"AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA"]
       addPairingCharacteristic:NO
      shouldAcceptSocketHandler:^BOOL(GNSSocket *socket) {
        return YES;
      }];

  GNSFakePeripheralManager *cbPeripheralManager = [[GNSFakePeripheralManager alloc] init];
  id mockCBPeripheralManager = OCMPartialMock(cbPeripheralManager);
  GNSPeripheralManager *peripheralManager = [[GNSPeripheralManager alloc]
      initWithPeripheralManager:(CBPeripheralManager *)mockCBPeripheralManager];

  [peripheralServiceManager addedToPeripheralManager:peripheralManager
                           bleServiceAddedCompletion:nil];

  [peripheralServiceManager willAddCBService];
  [peripheralServiceManager didAddCBServiceWithError:nil];

  GNCFakeCBCentral *central = [[GNCFakeCBCentral alloc] initWithIdentifier:[NSUUID UUID]
                                                  maximumUpdateValueLength:kPacketSize];

  OCMExpect([mockCBPeripheralManager
      setDesiredConnectionLatency:CBPeripheralManagerConnectionLatencyLow
                       forCentral:(CBCentral *)central]);
  [peripheralServiceManager central:(CBCentral *)central
       didSubscribeToCharacteristic:peripheralServiceManager.weaveOutgoingCharacteristic];
  OCMVerifyAll(mockCBPeripheralManager);
}

#pragma mark - Send data

// The send data tests run both managers on their own serial queue, `_queue`, and never wait on the
// main queue: tests above leave connection confirm packets queued on the main queue, and those
// assert on the packet counter if they run later.

// Creates the managers on `_queue`, the service manager with its BLE service added. The peripheral
// manager sends every value until a test says otherwise.
- (void)setUpSendDataManagers {
  _queue = dispatch_queue_create("GNSPeripheralServiceManagerTest", DISPATCH_QUEUE_SERIAL);
  _peripheralManager = [[GNSTestUpdateValuePeripheralManager alloc] initWithAdvertisedName:nil
                                                                         restoreIdentifier:nil
                                                                                     queue:_queue];
  _peripheralManager.updateValueResult = YES;
  NSMutableArray<GNSSocket *> *sockets = [NSMutableArray array];
  _sockets = sockets;
  _peripheralServiceManager = [[GNSPeripheralServiceManager alloc]
         initWithBleServiceUUID:[CBUUID UUIDWithString:@"AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA"]
       addPairingCharacteristic:NO
      shouldAcceptSocketHandler:^BOOL(GNSSocket *socket) {
        [sockets addObject:socket];
        return YES;
      }
                          queue:_queue];
  GNSPeripheralManager *peripheralManager = _peripheralManager;
  GNSPeripheralServiceManager *peripheralServiceManager = _peripheralServiceManager;
  dispatch_sync(_queue, ^{
    [peripheralServiceManager addedToPeripheralManager:peripheralManager
                             bleServiceAddedCompletion:nil];
    [peripheralServiceManager willAddCBService];
    [peripheralServiceManager didAddCBServiceWithError:nil];
  });
}

// Runs the blocks already queued on `_queue`, then the blocks those queued in turn (a send queues
// its update handler, and the handler queues the completion).
- (void)drainQueue {
  for (int round = 0; round < 2; round++) {
    dispatch_sync(_queue, ^{
    });
  }
}

// Connects a socket from `central` with a Weave connection request, once the connection confirm
// packet is sent.
- (GNSSocket *)connectSocketFromCentral:(GNCFakeCBCentral *)central {
  GNSPeripheralServiceManager *peripheralServiceManager = _peripheralServiceManager;
  dispatch_sync(_queue, ^{
    GNSFakeCBATTRequest *request = [[GNSFakeCBATTRequest alloc] init];
    request.central = (CBCentral *)central;
    request.characteristic = peripheralServiceManager.weaveIncomingCharacteristic;
    GNSWeaveConnectionRequestPacket *packet =
        [[GNSWeaveConnectionRequestPacket alloc] initWithMinVersion:1
                                                         maxVersion:1
                                                      maxPacketSize:0
                                                               data:nil];
    request.value = [packet serialize];
    [peripheralServiceManager processWriteRequest:(CBATTRequest *)request];
  });
  [self drainQueue];
  GNSSocket *socket = _sockets.lastObject;
  XCTAssertNotNil(socket);
  XCTAssertTrue(socket.isConnected);
  return socket;
}

- (GNCFakeCBCentral *)fakeCentral {
  return [[GNCFakeCBCentral alloc] initWithIdentifier:[NSUUID UUID]
                             maximumUpdateValueLength:kPacketSize];
}

// Sends one byte from the calling queue, like the connection above the socket does.
- (GNSSendCompletionRecorder *)sendDataOnSocket:(GNSSocket *)socket {
  GNSSendCompletionRecorder *recorder = [[GNSSendCompletionRecorder alloc] init];
  [_peripheralServiceManager sendData:[NSData dataWithBytes:"a" length:1]
                               socket:socket
                           completion:recorder.completion];
  return recorder;
}

- (void)unsubscribeCentral:(GNCFakeCBCentral *)central {
  GNSPeripheralServiceManager *peripheralServiceManager = _peripheralServiceManager;
  dispatch_sync(_queue, ^{
    [peripheralServiceManager central:(CBCentral *)central
        didUnsubscribeFromCharacteristic:peripheralServiceManager.weaveOutgoingCharacteristic];
  });
}

- (void)notifyReadyToUpdateSubscribers {
  GNSPeripheralManager *peripheralManager = _peripheralManager;
  CBPeripheralManager *cbPeripheralManager =
      (CBPeripheralManager *)[[GNSFakePeripheralManager alloc] init];
  dispatch_sync(_queue, ^{
    [peripheralManager peripheralManagerIsReadyToUpdateSubscribers:cbPeripheralManager];
  });
}

- (void)removeBleService {
  GNSPeripheralServiceManager *peripheralServiceManager = _peripheralServiceManager;
  dispatch_sync(_queue, ^{
    [peripheralServiceManager didRemoveCBService];
  });
}

- (void)testSendDataPendingWhenSocketDisconnectsCompletesWithNoConnectionError {
  [self setUpSendDataManagers];
  GNCFakeCBCentral *central = [self fakeCentral];
  GNSSocket *socket = [self connectSocketFromCentral:central];

  // The transmit queue is full: the value waits for the peripheral manager to be ready.
  _peripheralManager.updateValueResult = NO;
  _peripheralManager.updateValueCount = 0;
  GNSSendCompletionRecorder *completion = [self sendDataOnSocket:socket];
  [self drainQueue];
  XCTAssertEqual(_peripheralManager.updateValueCount, 1);
  XCTAssertEqual(completion.count, 0);

  // The central leaves while the value is pending.
  [self unsubscribeCentral:central];
  [self drainQueue];

  XCTAssertFalse(socket.isConnected);
  XCTAssertEqual(completion.count, 1);
  XCTAssertEqualObjects(completion.error.domain, kGNSSocketsErrorDomain);
  XCTAssertEqual(completion.error.code, GNSErrorNoConnection);
  // The value is not sent again once the central is gone.
  XCTAssertEqual(_peripheralManager.updateValueCount, 1);
}

- (void)testSendDataRescheduledThenSocketDisconnectsCompletesOnlyOnce {
  [self setUpSendDataManagers];
  GNCFakeCBCentral *central = [self fakeCentral];
  GNSSocket *socket = [self connectSocketFromCentral:central];

  _peripheralManager.updateValueResult = NO;
  _peripheralManager.updateValueCount = 0;
  GNSSendCompletionRecorder *completion = [self sendDataOnSocket:socket];
  [self drainQueue];

  // The peripheral manager is ready again but the transmit queue is still full: the value is
  // rescheduled once more.
  [self notifyReadyToUpdateSubscribers];
  [self drainQueue];
  XCTAssertEqual(_peripheralManager.updateValueCount, 2);
  XCTAssertEqual(completion.count, 0);
  GNSUpdateValueHandler handler = _peripheralManager.lastUpdateValueHandler;
  XCTAssertNotNil(handler);

  [self unsubscribeCentral:central];
  [self drainQueue];
  XCTAssertEqual(completion.count, 1);
  XCTAssertEqualObjects(completion.error.domain, kGNSSocketsErrorDomain);
  XCTAssertEqual(completion.error.code, GNSErrorNoConnection);

  // Neither a late ready notification nor the handler being called again completes it twice.
  [self notifyReadyToUpdateSubscribers];
  __block BOOL handlerResult = NO;
  dispatch_sync(_queue, ^{
    handlerResult = handler();
  });
  [self drainQueue];
  XCTAssertTrue(handlerResult);
  XCTAssertEqual(completion.count, 1);
  XCTAssertEqual(_peripheralManager.updateValueCount, 2);
}

- (void)testSendDataSentCompletesOnceWithoutError {
  [self setUpSendDataManagers];
  GNCFakeCBCentral *central = [self fakeCentral];
  GNSSocket *socket = [self connectSocketFromCentral:central];

  _peripheralManager.updateValueCount = 0;
  GNSSendCompletionRecorder *completion = [self sendDataOnSocket:socket];
  [self drainQueue];
  XCTAssertEqual(_peripheralManager.updateValueCount, 1);
  XCTAssertEqual(completion.count, 1);
  XCTAssertNil(completion.error);

  // Neither a later ready notification nor the disconnection completes it again.
  [self notifyReadyToUpdateSubscribers];
  [self unsubscribeCentral:central];
  [self drainQueue];
  XCTAssertEqual(completion.count, 1);
  XCTAssertEqual(_peripheralManager.updateValueCount, 1);
}

- (void)testSendDataRescheduledThenSentCompletesOnceWithoutError {
  [self setUpSendDataManagers];
  GNCFakeCBCentral *central = [self fakeCentral];
  GNSSocket *socket = [self connectSocketFromCentral:central];

  _peripheralManager.updateValueResult = NO;
  _peripheralManager.updateValueCount = 0;
  GNSSendCompletionRecorder *completion = [self sendDataOnSocket:socket];
  [self drainQueue];
  XCTAssertEqual(completion.count, 0);

  // The transmit queue has room again.
  _peripheralManager.updateValueResult = YES;
  [self notifyReadyToUpdateSubscribers];
  [self drainQueue];
  XCTAssertEqual(_peripheralManager.updateValueCount, 2);
  XCTAssertEqual(completion.count, 1);
  XCTAssertNil(completion.error);

  [self unsubscribeCentral:central];
  [self drainQueue];
  XCTAssertEqual(completion.count, 1);
  XCTAssertEqual(_peripheralManager.updateValueCount, 2);
}

- (void)testSendDataWhenServiceNotAddedCompletesWithoutError {
  [self setUpSendDataManagers];
  GNCFakeCBCentral *central = [self fakeCentral];
  GNSSocket *socket = [self connectSocketFromCentral:central];

  // The BLE service is removed while the socket is still connected.
  [self removeBleService];
  _peripheralManager.updateValueCount = 0;
  GNSSendCompletionRecorder *completion = [self sendDataOnSocket:socket];
  [self drainQueue];

  XCTAssertTrue(socket.isConnected);
  XCTAssertEqual(completion.count, 1);
  XCTAssertNil(completion.error);
  XCTAssertEqual(_peripheralManager.updateValueCount, 0);
}

- (void)testSendDataOnDisconnectedSocketFailsEvenWhenServiceNotAdded {
  [self setUpSendDataManagers];
  GNCFakeCBCentral *central = [self fakeCentral];
  GNSSocket *socket = [self connectSocketFromCentral:central];

  [self unsubscribeCentral:central];
  [self removeBleService];
  _peripheralManager.updateValueCount = 0;
  GNSSendCompletionRecorder *completion = [self sendDataOnSocket:socket];
  [self drainQueue];

  XCTAssertEqual(completion.count, 1);
  XCTAssertEqualObjects(completion.error.domain, kGNSSocketsErrorDomain);
  XCTAssertEqual(completion.error.code, GNSErrorNoConnection);
  XCTAssertEqual(_peripheralManager.updateValueCount, 0);
}

- (void)testSendDataAfterSocketDisconnectedFailsWithoutBeingQueued {
  [self setUpSendDataManagers];
  GNCFakeCBCentral *central = [self fakeCentral];
  GNSSocket *socket = [self connectSocketFromCentral:central];

  [self unsubscribeCentral:central];
  _peripheralManager.updateValueResult = NO;
  _peripheralManager.updateValueCount = 0;
  GNSSendCompletionRecorder *completion = [self sendDataOnSocket:socket];
  [self drainQueue];
  XCTAssertEqual(completion.count, 1);
  XCTAssertEqualObjects(completion.error.domain, kGNSSocketsErrorDomain);
  XCTAssertEqual(completion.error.code, GNSErrorNoConnection);

  // Nothing was left queued for the socket.
  [self notifyReadyToUpdateSubscribers];
  [self drainQueue];
  XCTAssertEqual(completion.count, 1);
  XCTAssertEqual(_peripheralManager.updateValueCount, 0);
}

// The first chunk of a payload is sent from the queue of the connection above the socket, not from
// the peripheral manager queue, so a send can race the central leaving. Each iteration sends from
// another queue while the peripheral manager queue disconnects the socket, at a different point of
// the send: before the send reaches the peripheral manager, while it is being attempted, or after
// it was queued.
- (void)testSendDataFromAnotherQueueRacingDisconnectCompletesOnce {
  static const int kIterations = 200;
  [self setUpSendDataManagers];
  GNSPeripheralServiceManager *peripheralServiceManager = _peripheralServiceManager;
  dispatch_queue_t senderQueue =
      dispatch_queue_create("GNSPeripheralServiceManagerTest.sender", DISPATCH_QUEUE_SERIAL);

  for (int iteration = 0; iteration < kIterations; iteration++) {
    _peripheralManager.updateValueResult = YES;
    _peripheralManager.updateValueDelay = 0;
    GNCFakeCBCentral *central = [self fakeCentral];
    GNSSocket *socket = [self connectSocketFromCentral:central];

    // The transmit queue is full and each attempt takes a while, which widens the window between
    // checking the socket and queueing the value.
    _peripheralManager.updateValueResult = NO;
    _peripheralManager.updateValueDelay = 0.0002;
    GNSSendCompletionRecorder *completion = [[GNSSendCompletionRecorder alloc] init];
    dispatch_async(senderQueue, ^{
      [peripheralServiceManager sendData:[NSData dataWithBytes:"a" length:1]
                                  socket:socket
                              completion:completion.completion];
    });
    // The central leaves 0 to 0.4 ms later.
    [NSThread sleepForTimeInterval:(iteration % 5) * 0.0001];
    [self unsubscribeCentral:central];

    BOOL completed =
        dispatch_semaphore_wait(completion.called,
                                dispatch_time(DISPATCH_TIME_NOW, (int64_t)NSEC_PER_SEC)) == 0;
    [self drainQueue];
    if (!completed || completion.count != 1 || completion.error.code != GNSErrorNoConnection) {
      XCTFail(@"Iteration %d: %d completions, error %@", iteration, completion.count,
              completion.error);
      break;
    }
  }
}

#pragma mark - Description

- (void)testSocketReady {
  GNSPeripheralServiceManager *peripheralServiceManager = [[GNSPeripheralServiceManager alloc]
         initWithBleServiceUUID:[CBUUID UUIDWithString:@"AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA"]
       addPairingCharacteristic:NO
      shouldAcceptSocketHandler:^BOOL(GNSSocket *socket) {
        return YES;
      }];
  GNCFakeCBCentral *central = [[GNCFakeCBCentral alloc] initWithIdentifier:[NSUUID UUID]
                                                  maximumUpdateValueLength:kPacketSize];
  GNSSocket *socket = [[GNSSocket alloc] initWithOwner:peripheralServiceManager
                                           centralPeer:(CBCentral *)central
                                                 queue:dispatch_get_main_queue()];
  id mockSocket = OCMPartialMock(socket);
  OCMExpect([mockSocket didConnect]);
  [peripheralServiceManager socketReady:mockSocket];
  OCMVerifyAll(mockSocket);
}

- (void)testSocketServiceIdentifier {
  CBUUID *serviceUUID = [CBUUID UUIDWithString:@"AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA"];
  GNSPeripheralServiceManager *peripheralServiceManager =
      [[GNSPeripheralServiceManager alloc] initWithBleServiceUUID:serviceUUID
                                         addPairingCharacteristic:NO
                                        shouldAcceptSocketHandler:^BOOL(GNSSocket *socket) {
                                          return YES;
                                        }];
  GNCFakeCBCentral *central = [[GNCFakeCBCentral alloc] initWithIdentifier:[NSUUID UUID]
                                                  maximumUpdateValueLength:kPacketSize];
  GNSSocket *socket = [[GNSSocket alloc] initWithOwner:peripheralServiceManager
                                           centralPeer:(CBCentral *)central
                                                 queue:dispatch_get_main_queue()];
  XCTAssertEqualObjects([peripheralServiceManager socketServiceIdentifier:socket].UUIDString,
                        serviceUUID.UUIDString);
}

- (void)testBluetoothServiceStateDescriptionViaDescription {
  CBUUID *serviceUUID = [CBUUID UUIDWithString:@"3C672799-2B3F-4D93-9E57-29D5C5B01092"];
  GNSPeripheralServiceManager *peripheralServiceManager =
      [[GNSPeripheralServiceManager alloc] initWithBleServiceUUID:serviceUUID
                                         addPairingCharacteristic:NO
                                        shouldAcceptSocketHandler:^BOOL(GNSSocket *socket) {
                                          return YES;
                                        }];

  // Initial state: NotAdded
  XCTAssertTrue(
      [[peripheralServiceManager description] containsString:@"CBService state: NotAdded"],
      @"Description should indicate NotAdded state initially: %@",
      [peripheralServiceManager description]);

  // State: AddInProgress
  [peripheralServiceManager willAddCBService];
  XCTAssertTrue(
      [[peripheralServiceManager description] containsString:@"CBService state: AddInProgress"],
      @"Description should indicate AddInProgress state after willAddCBService: %@",
      [peripheralServiceManager description]);

  // State: Added
  [peripheralServiceManager didAddCBServiceWithError:nil];
  XCTAssertTrue([[peripheralServiceManager description] containsString:@"CBService state: Added"],
                @"Description should indicate Added state after didAddCBService: %@",
                [peripheralServiceManager description]);

  // State: NotAdded again
  [peripheralServiceManager didRemoveCBService];
  XCTAssertTrue(
      [[peripheralServiceManager description] containsString:@"CBService state: NotAdded"],
      @"Description should indicate NotAdded state after didRemoveCBService: %@",
      [peripheralServiceManager description]);
}

@end
