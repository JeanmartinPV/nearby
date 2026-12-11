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

#import "internal/platform/implementation/apple/Mediums/BLE/GNCBLEMedium.h"

#import <CoreBluetooth/CoreBluetooth.h>
#import <Foundation/Foundation.h>
#import <XCTest/XCTest.h>

#import "internal/platform/implementation/apple/Mediums/BLE/GNCBLEError.h"
#import "internal/platform/implementation/apple/Mediums/BLE/GNCBLEGATTClient.h"
#import "internal/platform/implementation/apple/Mediums/BLE/GNCBLEGATTServer.h"
#import "internal/platform/implementation/apple/Mediums/BLE/GNCPeripheral.h"
#import "internal/platform/implementation/apple/Mediums/BLE/Tests/GNCBLEL2CAPClient+Testing.h"
#import "internal/platform/implementation/apple/Mediums/BLE/Tests/GNCBLEMedium+Testing.h"
#import "internal/platform/implementation/apple/Mediums/BLE/Tests/GNCFakeCentralManager.h"
#import "internal/platform/implementation/apple/Mediums/BLE/Tests/GNCFakePeripheral.h"
#import "internal/platform/implementation/apple/Mediums/BLE/Tests/GNCFakePeripheralManager.h"

#include "connections/implementation/flags/nearby_connections_feature_flags.h"
#include "internal/flags/nearby_flags.h"

static NSString *const kServiceUUID = @"0000FEF3-0000-1000-8000-00805F9B34FB";

// Settle times for a cancelled GATT connection: one the tests outwait, and one they never reach.
static const NSTimeInterval kShortSettleTimeout = 0.3;
static const NSTimeInterval kLongSettleTimeout = 60;
// How long the tests wait for a short settle time to pass.
static const NSTimeInterval kShortSettleWait = 1.0;

@interface GNCBLEMediumTest : XCTestCase
@end

@implementation GNCBLEMediumTest

- (void)tearDown {
  nearby::NearbyFlags::GetInstance().ResetOverridedValues();
  [super tearDown];
}

- (void)testInit_allocatesMultiplexerWhenFlagEnabled {
  for (NSNumber *enabled in @[ @NO, @YES ]) {
    nearby::NearbyFlags::GetInstance().OverrideBoolFlagValue(
        nearby::connections::config_package_nearby::nearby_connections_feature::
            kEnableSharedPeripheralManager,
        enabled.boolValue);
    GNCFakeCentralManager *fakeCentralManager = [[GNCFakeCentralManager alloc] init];
    GNCFakePeripheralManager *fakePeripheralManager = [[GNCFakePeripheralManager alloc] init];

    GNCBLEMedium *medium = [[GNCBLEMedium alloc] initWithCentralManager:fakeCentralManager
                                                      peripheralManager:fakePeripheralManager
                                                                  queue:dispatch_get_main_queue()];

    id multiplexer = [medium valueForKey:@"_multiplexer"];
    if (enabled.boolValue) {
      XCTAssertNotNil(multiplexer);
      XCTAssertEqual(fakePeripheralManager.peripheralDelegate, multiplexer);
    } else {
      XCTAssertNil(multiplexer);
      XCTAssertNil(fakePeripheralManager.peripheralDelegate);
    }
  }
}

#pragma mark - Supports Extended Advertisements

- (void)testSupportsExtendedAdvertisements {
  for (NSNumber *enabled in @[ @NO, @YES ]) {
    nearby::NearbyFlags::GetInstance().OverrideBoolFlagValue(
        nearby::connections::config_package_nearby::nearby_connections_feature::
            kEnableSharedPeripheralManager,
        enabled.boolValue);
    GNCFakeCentralManager *fakeCentralManager = [[GNCFakeCentralManager alloc] init];
    GNCFakePeripheralManager *fakePeripheralManager = [[GNCFakePeripheralManager alloc] init];

    GNCBLEMedium *medium = [[GNCBLEMedium alloc] initWithCentralManager:fakeCentralManager
                                                      peripheralManager:fakePeripheralManager
                                                                  queue:dispatch_get_main_queue()];

    XCTAssertFalse([medium supportsExtendedAdvertisements]);
  }
}

#pragma mark - Start Scanning

- (void)testStartScanning {
  for (NSNumber *enabled in @[ @NO, @YES ]) {
    nearby::NearbyFlags::GetInstance().OverrideBoolFlagValue(
        nearby::connections::config_package_nearby::nearby_connections_feature::
            kEnableSharedPeripheralManager,
        enabled.boolValue);
    GNCFakeCentralManager *fakeCentralManager = [[GNCFakeCentralManager alloc] init];
    GNCFakePeripheralManager *fakePeripheralManager = [[GNCFakePeripheralManager alloc] init];
    GNCBLEMedium *medium = [[GNCBLEMedium alloc] initWithCentralManager:fakeCentralManager
                                                      peripheralManager:fakePeripheralManager
                                                                  queue:dispatch_get_main_queue()];
    XCTestExpectation *startScanningExpectation =
        [[XCTestExpectation alloc] initWithDescription:@"Start scanning."];
    XCTestExpectation *advertisementFoundExpectation =
        [[XCTestExpectation alloc] initWithDescription:@"Advertisement found."];
    CBUUID *serviceUUID = [CBUUID UUIDWithString:kServiceUUID];

    [fakeCentralManager simulateCentralManagerDidUpdateState:CBManagerStatePoweredOn];

    [medium startScanningForService:serviceUUID
        advertisementFoundHandler:^(id<GNCPeripheral> peripheral,
                                    NSDictionary<CBUUID *, NSData *> *data) {
          NSDictionary<CBUUID *, NSData *> *expected = @{
            serviceUUID : [@"test" dataUsingEncoding:NSUTF8StringEncoding],
          };
          XCTAssertEqualObjects(expected, data);
          [advertisementFoundExpectation fulfill];
        }
        completionHandler:^(NSError *error) {
          XCTAssertNil(error);
          [startScanningExpectation fulfill];
        }];

    [self waitForExpectations:@[ startScanningExpectation ] timeout:3];

    XCTAssertEqualObjects(@[ serviceUUID ], fakeCentralManager.serviceUUIDs);

    [fakeCentralManager
        simulateCentralManagerDidDiscoverPeripheral:[[GNCFakePeripheral alloc] init]
                                  advertisementData:@{
                                    CBAdvertisementDataLocalNameKey : @"dGVzdA",
                                    CBAdvertisementDataServiceUUIDsKey : @[ serviceUUID ],
                                  }];

    [self waitForExpectations:@[ advertisementFoundExpectation ] timeout:3];
  }
}

- (void)testAlreadyScanning {
  for (NSNumber *enabled in @[ @NO, @YES ]) {
    nearby::NearbyFlags::GetInstance().OverrideBoolFlagValue(
        nearby::connections::config_package_nearby::nearby_connections_feature::
            kEnableSharedPeripheralManager,
        enabled.boolValue);
    GNCFakeCentralManager *fakeCentralManager = [[GNCFakeCentralManager alloc] init];
    GNCFakePeripheralManager *fakePeripheralManager = [[GNCFakePeripheralManager alloc] init];
    GNCBLEMedium *medium = [[GNCBLEMedium alloc] initWithCentralManager:fakeCentralManager
                                                      peripheralManager:fakePeripheralManager
                                                                  queue:dispatch_get_main_queue()];
    XCTestExpectation *expectation =
        [[XCTestExpectation alloc] initWithDescription:@"Start scanning."];

    [medium startScanningForService:[CBUUID UUIDWithString:kServiceUUID]
          advertisementFoundHandler:^(id<GNCPeripheral> peripheral,
                                      NSDictionary<CBUUID *, NSData *> *data) {
          }
                  completionHandler:nil];

    [medium startScanningForService:[CBUUID UUIDWithString:kServiceUUID]
        advertisementFoundHandler:^(id<GNCPeripheral> peripheral,
                                    NSDictionary<CBUUID *, NSData *> *data) {
        }
        completionHandler:^(NSError *error) {
          XCTAssertNotNil(error);
          [expectation fulfill];
        }];

    [self waitForExpectations:@[ expectation ] timeout:3];
  }
}

- (void)testStartStopStartScanning {
  for (NSNumber *enabled in @[ @NO, @YES ]) {
    nearby::NearbyFlags::GetInstance().OverrideBoolFlagValue(
        nearby::connections::config_package_nearby::nearby_connections_feature::
            kEnableSharedPeripheralManager,
        enabled.boolValue);
    GNCFakeCentralManager *fakeCentralManager = [[GNCFakeCentralManager alloc] init];
    GNCFakePeripheralManager *fakePeripheralManager = [[GNCFakePeripheralManager alloc] init];
    GNCBLEMedium *medium = [[GNCBLEMedium alloc] initWithCentralManager:fakeCentralManager
                                                      peripheralManager:fakePeripheralManager
                                                                  queue:dispatch_get_main_queue()];
    XCTestExpectation *expectation =
        [[XCTestExpectation alloc] initWithDescription:@"Start scanning."];

    CBUUID *serviceUUID = [CBUUID UUIDWithString:kServiceUUID];

    [medium startScanningForService:serviceUUID
        advertisementFoundHandler:^(id<GNCPeripheral> peripheral,
                                    NSDictionary<CBUUID *, NSData *> *data) {
        }
        completionHandler:^(NSError *error) {
          XCTAssertNil(error);
          [medium stopScanningWithCompletionHandler:^(NSError *error) {
            XCTAssertNil(error);
            [medium startScanningForService:serviceUUID
                advertisementFoundHandler:^(id<GNCPeripheral> peripheral,
                                            NSDictionary<CBUUID *, NSData *> *data) {
                }
                completionHandler:^(NSError *error) {
                  XCTAssertNil(error);
                  [expectation fulfill];
                }];
          }];
        }];

    [self waitForExpectations:@[ expectation ] timeout:3];
  }
}

#pragma mark - Decode Advertisement Data

- (void)testDecodeAndroidStyleAdvertisementData {
  for (NSNumber *enabled in @[ @NO, @YES ]) {
    nearby::NearbyFlags::GetInstance().OverrideBoolFlagValue(
        nearby::connections::config_package_nearby::nearby_connections_feature::
            kEnableSharedPeripheralManager,
        enabled.boolValue);
    GNCFakeCentralManager *fakeCentralManager = [[GNCFakeCentralManager alloc] init];
    GNCFakePeripheralManager *fakePeripheralManager = [[GNCFakePeripheralManager alloc] init];
    GNCBLEMedium *medium = [[GNCBLEMedium alloc] initWithCentralManager:fakeCentralManager
                                                      peripheralManager:fakePeripheralManager
                                                                  queue:dispatch_get_main_queue()];
    CBUUID *serviceUUID = [CBUUID UUIDWithString:kServiceUUID];

    NSDictionary<CBUUID *, NSData *> *expected = @{
      serviceUUID : [@"test" dataUsingEncoding:NSUTF8StringEncoding],
    };

    NSDictionary<NSString *, id> *data = @{
      CBAdvertisementDataServiceDataKey : @{
        serviceUUID : [@"test" dataUsingEncoding:NSUTF8StringEncoding],
      },
    };
    NSDictionary<CBUUID *, NSData *> *actual = [medium decodeAdvertisementData:data];

    XCTAssertEqualObjects(expected, actual);
  }
}

- (void)testDecodeAndroidStyleAdvertisementDataWithLocalName {
  for (NSNumber *enabled in @[ @NO, @YES ]) {
    nearby::NearbyFlags::GetInstance().OverrideBoolFlagValue(
        nearby::connections::config_package_nearby::nearby_connections_feature::
            kEnableSharedPeripheralManager,
        enabled.boolValue);
    GNCFakeCentralManager *fakeCentralManager = [[GNCFakeCentralManager alloc] init];
    GNCFakePeripheralManager *fakePeripheralManager = [[GNCFakePeripheralManager alloc] init];
    GNCBLEMedium *medium = [[GNCBLEMedium alloc] initWithCentralManager:fakeCentralManager
                                                      peripheralManager:fakePeripheralManager
                                                                  queue:dispatch_get_main_queue()];
    CBUUID *serviceUUID = [CBUUID UUIDWithString:kServiceUUID];

    NSDictionary<CBUUID *, NSData *> *expected = @{
      serviceUUID : [@"test" dataUsingEncoding:NSUTF8StringEncoding],
    };

    NSDictionary<NSString *, id> *data = @{
      CBAdvertisementDataLocalNameKey : @"Nearby",  // Just happens to be base64 decodable.
      CBAdvertisementDataServiceUUIDsKey : @[ serviceUUID ],
      CBAdvertisementDataServiceDataKey : @{
        serviceUUID : [@"test" dataUsingEncoding:NSUTF8StringEncoding],
      },
    };
    NSDictionary<CBUUID *, NSData *> *actual = [medium decodeAdvertisementData:data];

    XCTAssertEqualObjects(expected, actual);
  }
}

- (void)testDecodeAppleStyleAdvertisementData {
  for (NSNumber *enabled in @[ @NO, @YES ]) {
    nearby::NearbyFlags::GetInstance().OverrideBoolFlagValue(
        nearby::connections::config_package_nearby::nearby_connections_feature::
            kEnableSharedPeripheralManager,
        enabled.boolValue);
    GNCFakeCentralManager *fakeCentralManager = [[GNCFakeCentralManager alloc] init];
    GNCFakePeripheralManager *fakePeripheralManager = [[GNCFakePeripheralManager alloc] init];
    GNCBLEMedium *medium = [[GNCBLEMedium alloc] initWithCentralManager:fakeCentralManager
                                                      peripheralManager:fakePeripheralManager
                                                                  queue:dispatch_get_main_queue()];
    CBUUID *serviceUUID = [CBUUID UUIDWithString:kServiceUUID];

    NSDictionary<CBUUID *, NSData *> *expected = @{
      serviceUUID : [@"test" dataUsingEncoding:NSUTF8StringEncoding],
    };

    NSDictionary<NSString *, id> *data = @{
      CBAdvertisementDataLocalNameKey : @"dGVzdA",
      CBAdvertisementDataServiceUUIDsKey : @[ serviceUUID ],
    };
    NSDictionary<CBUUID *, NSData *> *actual = [medium decodeAdvertisementData:data];

    XCTAssertEqualObjects(expected, actual);
  }
}

- (void)testDecodeInvalidAdvertisementData {
  for (NSNumber *enabled in @[ @NO, @YES ]) {
    nearby::NearbyFlags::GetInstance().OverrideBoolFlagValue(
        nearby::connections::config_package_nearby::nearby_connections_feature::
            kEnableSharedPeripheralManager,
        enabled.boolValue);
    GNCFakeCentralManager *fakeCentralManager = [[GNCFakeCentralManager alloc] init];
    GNCFakePeripheralManager *fakePeripheralManager = [[GNCFakePeripheralManager alloc] init];
    GNCBLEMedium *medium = [[GNCBLEMedium alloc] initWithCentralManager:fakeCentralManager
                                                      peripheralManager:fakePeripheralManager
                                                                  queue:dispatch_get_main_queue()];
    CBUUID *serviceUUID = [CBUUID UUIDWithString:kServiceUUID];

    NSDictionary<NSString *, id> *data = @{
      CBAdvertisementDataLocalNameKey : @"!@#$",
      CBAdvertisementDataServiceUUIDsKey : @[ serviceUUID ],
    };
    NSDictionary<CBUUID *, NSData *> *actual = [medium decodeAdvertisementData:data];

    XCTAssertEqualObjects(@{}, actual);
  }
}

- (void)testDecodeEmptyAdvertisementData {
  for (NSNumber *enabled in @[ @NO, @YES ]) {
    nearby::NearbyFlags::GetInstance().OverrideBoolFlagValue(
        nearby::connections::config_package_nearby::nearby_connections_feature::
            kEnableSharedPeripheralManager,
        enabled.boolValue);
    GNCFakeCentralManager *fakeCentralManager = [[GNCFakeCentralManager alloc] init];
    GNCFakePeripheralManager *fakePeripheralManager = [[GNCFakePeripheralManager alloc] init];
    GNCBLEMedium *medium = [[GNCBLEMedium alloc] initWithCentralManager:fakeCentralManager
                                                      peripheralManager:fakePeripheralManager
                                                                  queue:dispatch_get_main_queue()];

    NSDictionary<CBUUID *, NSData *> *actual = [medium decodeAdvertisementData:@{}];

    XCTAssertEqualObjects(@{}, actual);
  }
}

#pragma mark - Start GATT Server

- (void)testStartGATTServer {
  for (NSNumber *enabled in @[ @NO, @YES ]) {
    nearby::NearbyFlags::GetInstance().OverrideBoolFlagValue(
        nearby::connections::config_package_nearby::nearby_connections_feature::
            kEnableSharedPeripheralManager,
        enabled.boolValue);
    GNCFakeCentralManager *fakeCentralManager = [[GNCFakeCentralManager alloc] init];
    GNCFakePeripheralManager *fakePeripheralManager = [[GNCFakePeripheralManager alloc] init];
    GNCBLEMedium *medium = [[GNCBLEMedium alloc] initWithCentralManager:fakeCentralManager
                                                      peripheralManager:fakePeripheralManager
                                                                  queue:dispatch_get_main_queue()];
    XCTestExpectation *expectation =
        [[XCTestExpectation alloc] initWithDescription:@"Start GATT server."];

    [medium startGATTServerWithCompletionHandler:^(GNCBLEGATTServer *server, NSError *error) {
      XCTAssertNotNil(server);
      XCTAssertNil(error);

      // Verify internal structure based on flag
      id mediumManager = [medium valueForKey:@"_peripheralManager"];
      id serverManager = [server valueForKey:@"_peripheralManager"];

      if (enabled.boolValue) {
        XCTAssertEqual(mediumManager, serverManager);
        id multiplexer = [medium valueForKey:@"_multiplexer"];
        XCTAssertEqual([mediumManager peripheralDelegate], multiplexer);
      } else {
        XCTAssertNotEqual(mediumManager, serverManager);
        id manager = [server valueForKey:@"_peripheralManager"];
        XCTAssertEqual([manager peripheralDelegate], server);
      }

      [expectation fulfill];
    }];

    [self waitForExpectations:@[ expectation ] timeout:3];
  }
}

#pragma mark - Start Advertising

- (void)testStartAdvertising {
  for (NSNumber *enabled in @[ @NO, @YES ]) {
    nearby::NearbyFlags::GetInstance().OverrideBoolFlagValue(
        nearby::connections::config_package_nearby::nearby_connections_feature::
            kEnableSharedPeripheralManager,
        enabled.boolValue);
    GNCFakeCentralManager *fakeCentralManager = [[GNCFakeCentralManager alloc] init];
    GNCFakePeripheralManager *fakePeripheralManager = [[GNCFakePeripheralManager alloc] init];
    GNCBLEMedium *medium = [[GNCBLEMedium alloc] initWithCentralManager:fakeCentralManager
                                                      peripheralManager:fakePeripheralManager
                                                                  queue:dispatch_get_main_queue()];
    XCTestExpectation *expectation =
        [[XCTestExpectation alloc] initWithDescription:@"Start advertising."];

    // Start advertising is fully covered with @c GNCBLEGATTServer tests. We are passing invalid
    // advertising data here so we can test code paths relevant to @c GNCBLEMedium, but bail early
    // enough to avoid making actual CoreBluetooth calls.
    [medium startAdvertisingData:@{}
               completionHandler:^(NSError *error) {
                 XCTAssertNotNil(error);
                 [expectation fulfill];
               }];

    [self waitForExpectations:@[ expectation ] timeout:3];
  }
}

- (void)testStopAdvertising {
  for (NSNumber *enabled in @[ @NO, @YES ]) {
    nearby::NearbyFlags::GetInstance().OverrideBoolFlagValue(
        nearby::connections::config_package_nearby::nearby_connections_feature::
            kEnableSharedPeripheralManager,
        enabled.boolValue);
    GNCFakeCentralManager *fakeCentralManager = [[GNCFakeCentralManager alloc] init];
    GNCFakePeripheralManager *fakePeripheralManager = [[GNCFakePeripheralManager alloc] init];
    GNCBLEMedium *medium = [[GNCBLEMedium alloc] initWithCentralManager:fakeCentralManager
                                                      peripheralManager:fakePeripheralManager
                                                                  queue:dispatch_get_main_queue()];
    XCTestExpectation *expectation =
        [[XCTestExpectation alloc] initWithDescription:@"Stop advertising."];

    // Stop advertising is fully covered with @c GNCBLEGATTServer tests. We are only testing stopping
    // without having started which tests the code paths relevant to @c GNCBLEMedium.
    [medium stopAdvertisingWithCompletionHandler:^(NSError *error) {
      XCTAssertNil(error);
      [expectation fulfill];
    }];

    [self waitForExpectations:@[ expectation ] timeout:3];
  }
}

#pragma mark - Open L2CAP Channel

- (void)testOpenL2CAPServerSocket {
  for (NSNumber *enabled in @[ @NO, @YES ]) {
    nearby::NearbyFlags::GetInstance().OverrideBoolFlagValue(
        nearby::connections::config_package_nearby::nearby_connections_feature::
            kEnableSharedPeripheralManager,
        enabled.boolValue);
    GNCFakeCentralManager *fakeCentralManager = [[GNCFakeCentralManager alloc] init];
    GNCFakePeripheralManager *fakePeripheralManager = [[GNCFakePeripheralManager alloc] init];
    GNCBLEMedium *medium = [[GNCBLEMedium alloc] initWithCentralManager:fakeCentralManager
                                                      peripheralManager:fakePeripheralManager
                                                                  queue:dispatch_get_main_queue()];
    XCTestExpectation *psmPublishedexpectation =
        [[XCTestExpectation alloc] initWithDescription:@"PSM published."];
    XCTestExpectation *channelOpenedexpectation =
        [[XCTestExpectation alloc] initWithDescription:@"Channel opened."];

    [fakePeripheralManager simulatePeripheralManagerDidUpdateState:CBManagerStatePoweredOn];

    // Open L2CAP server is fully covered with @c GNCBLEL2CAPServer tests.
    [medium
        openL2CAPServerWithPSMPublishedCompletionHandler:^(uint16_t PSM, NSError *error) {
          XCTAssertEqual(PSM, fakePeripheralManager.PSM);
          XCTAssertNil(error);
          [psmPublishedexpectation fulfill];
        }
        channelOpenedCompletionHandler:^(GNCBLEL2CAPStream *stream, NSError *error) {
          XCTAssertNil(error);
          [channelOpenedexpectation fulfill];
        }
        peripheralManager:fakePeripheralManager];

    [self waitForExpectations:@[ psmPublishedexpectation ] timeout:0.1];
    [self waitForExpectations:@[ channelOpenedexpectation ] timeout:0.5];
  }
}

- (void)testSuccessfulOpenL2CAPChannel {
  for (NSNumber *enabled in @[ @NO, @YES ]) {
    nearby::NearbyFlags::GetInstance().OverrideBoolFlagValue(
        nearby::connections::config_package_nearby::nearby_connections_feature::
            kEnableSharedPeripheralManager,
        enabled.boolValue);
    GNCFakeCentralManager *fakeCentralManager = [[GNCFakeCentralManager alloc] init];
    GNCFakePeripheralManager *fakePeripheralManager = [[GNCFakePeripheralManager alloc] init];
    GNCBLEMedium *medium = [[GNCBLEMedium alloc] initWithCentralManager:fakeCentralManager
                                                      peripheralManager:fakePeripheralManager
                                                                  queue:dispatch_get_main_queue()];
    XCTestExpectation *expectation =
        [[XCTestExpectation alloc] initWithDescription:@"Open L2CAP channel."];

    GNCFakePeripheral *fakePeripheral = [[GNCFakePeripheral alloc] init];
    GNCBLEL2CAPClient *l2capClient =
        [[GNCBLEL2CAPClient alloc] initWithQueue:nil
                     requestDisconnectionHandler:^(id<GNCPeripheral> _Nonnull peripheral){
                     }];
    [medium setL2CAPClient:l2capClient];
    [medium openL2CAPChannelWithPSM:123
                         peripheral:fakePeripheral
                  completionHandler:^(GNCBLEL2CAPStream *_Nullable stream, NSError *_Nullable error) {
                    [expectation fulfill];
                  }];

    [self waitForExpectations:@[ expectation ] timeout:3];
  }
}

#pragma mark - Connect

- (void)testSuccessfulConnect {
  for (NSNumber *enabled in @[ @NO, @YES ]) {
    nearby::NearbyFlags::GetInstance().OverrideBoolFlagValue(
        nearby::connections::config_package_nearby::nearby_connections_feature::
            kEnableSharedPeripheralManager,
        enabled.boolValue);
    GNCFakeCentralManager *fakeCentralManager = [[GNCFakeCentralManager alloc] init];
    GNCFakePeripheralManager *fakePeripheralManager = [[GNCFakePeripheralManager alloc] init];
    GNCBLEMedium *medium = [[GNCBLEMedium alloc] initWithCentralManager:fakeCentralManager
                                                      peripheralManager:fakePeripheralManager
                                                                  queue:dispatch_get_main_queue()];
    XCTestExpectation *expectation = [[XCTestExpectation alloc] initWithDescription:@"Connect."];

    [medium connectToGATTServerForPeripheral:[[GNCFakePeripheral alloc] init]
                        disconnectionHandler:nil
                           completionHandler:^(GNCBLEGATTClient *client, NSError *error) {
                             XCTAssertNotNil(client);
                             XCTAssertNil(error);
                             [expectation fulfill];
                           }];

    [self waitForExpectations:@[ expectation ] timeout:3];
  }
}

- (void)testFailedConnect {
  for (NSNumber *enabled in @[ @NO, @YES ]) {
    nearby::NearbyFlags::GetInstance().OverrideBoolFlagValue(
        nearby::connections::config_package_nearby::nearby_connections_feature::
            kEnableSharedPeripheralManager,
        enabled.boolValue);
    GNCFakeCentralManager *fakeCentralManager = [[GNCFakeCentralManager alloc] init];
    GNCFakePeripheralManager *fakePeripheralManager = [[GNCFakePeripheralManager alloc] init];
    GNCBLEMedium *medium = [[GNCBLEMedium alloc] initWithCentralManager:fakeCentralManager
                                                      peripheralManager:fakePeripheralManager
                                                                  queue:dispatch_get_main_queue()];
    XCTestExpectation *expectation = [[XCTestExpectation alloc] initWithDescription:@"Connect."];

    fakeCentralManager.didFailToConnectPeripheralError = [NSError errorWithDomain:@"fake"
                                                                             code:0
                                                                         userInfo:nil];

    [medium connectToGATTServerForPeripheral:[[GNCFakePeripheral alloc] init]
                        disconnectionHandler:nil
                           completionHandler:^(GNCBLEGATTClient *client, NSError *error) {
                             XCTAssertNil(client);
                             XCTAssertNotNil(error);
                             [expectation fulfill];
                           }];

    [self waitForExpectations:@[ expectation ] timeout:3];
  }
}

- (void)testDisconnect {
  for (NSNumber *enabled in @[ @NO, @YES ]) {
    nearby::NearbyFlags::GetInstance().OverrideBoolFlagValue(
        nearby::connections::config_package_nearby::nearby_connections_feature::
            kEnableSharedPeripheralManager,
        enabled.boolValue);
    GNCFakeCentralManager *fakeCentralManager = [[GNCFakeCentralManager alloc] init];
    GNCFakePeripheralManager *fakePeripheralManager = [[GNCFakePeripheralManager alloc] init];
    GNCBLEMedium *medium = [[GNCBLEMedium alloc] initWithCentralManager:fakeCentralManager
                                                      peripheralManager:fakePeripheralManager
                                                                  queue:dispatch_get_main_queue()];
    XCTestExpectation *disconnectExpectation =
        [[XCTestExpectation alloc] initWithDescription:@"Disconnect."];

    GNCFakePeripheral *peripheral = [[GNCFakePeripheral alloc] init];

    [medium connectToGATTServerForPeripheral:peripheral
        disconnectionHandler:^() {
          [disconnectExpectation fulfill];
        }
        completionHandler:^(GNCBLEGATTClient *client, NSError *error) {
          XCTAssertNotNil(client);
          XCTAssertNil(error);
          [client disconnect];
        }];

    [self waitForExpectations:@[ disconnectExpectation ] timeout:3];
  }
}

#pragma mark - Cancel GATT Connection

// Waits until every block the medium has already queued on the main queue has run.
- (void)waitForMainQueue {
  XCTestExpectation *expectation = [[XCTestExpectation alloc] initWithDescription:@"Main queue."];
  dispatch_async(dispatch_get_main_queue(), ^{
    [expectation fulfill];
  });
  [self waitForExpectations:@[ expectation ] timeout:3];
}

- (void)testCancelAllGATTConnections_cancelsConnectedPeripheral {
  GNCFakeCentralManager *fakeCentralManager = [[GNCFakeCentralManager alloc] init];
  GNCBLEMedium *medium = [[GNCBLEMedium alloc] initWithCentralManager:fakeCentralManager
                                                    peripheralManager:nil
                                                                queue:dispatch_get_main_queue()];
  GNCFakePeripheral *peripheral = [[GNCFakePeripheral alloc] init];
  __block NSInteger completionCount = 0;
  __block NSInteger disconnectionCount = 0;

  [medium connectToGATTServerForPeripheral:peripheral
      disconnectionHandler:^() {
        disconnectionCount++;
      }
      completionHandler:^(GNCBLEGATTClient *client, NSError *error) {
        XCTAssertNotNil(client);
        XCTAssertNil(error);
        completionCount++;
      }];
  [self waitForMainQueue];
  XCTAssertEqual(completionCount, 1);

  [medium cancelAllGATTConnections];
  [self waitForMainQueue];

  XCTAssertEqualObjects(fakeCentralManager.cancelledPeripheralIdentifiers,
                        @[ peripheral.identifier ]);
  XCTAssertEqual(disconnectionCount, 1);
  // A connection that has already completed is not answered a second time.
  XCTAssertEqual(completionCount, 1);
}

- (void)testCancelGATTConnection_pendingConnectionCompletesOnceWithError {
  GNCFakeCentralManager *fakeCentralManager = [[GNCFakeCentralManager alloc] init];
  fakeCentralManager.leavesConnectionsPending = YES;
  GNCBLEMedium *medium = [[GNCBLEMedium alloc] initWithCentralManager:fakeCentralManager
                                                    peripheralManager:nil
                                                                queue:dispatch_get_main_queue()];
  GNCFakePeripheral *peripheral = [[GNCFakePeripheral alloc] init];
  __block NSInteger completionCount = 0;
  __block NSError *completionError = nil;

  [medium connectToGATTServerForPeripheral:peripheral
                      disconnectionHandler:nil
                         completionHandler:^(GNCBLEGATTClient *client, NSError *error) {
                           XCTAssertNil(client);
                           completionError = error;
                           completionCount++;
                         }];
  [self waitForMainQueue];
  XCTAssertEqual(completionCount, 0);

  [medium cancelGATTConnectionToPeripheral:peripheral];
  [self waitForMainQueue];

  XCTAssertEqualObjects(fakeCentralManager.cancelledPeripheralIdentifiers,
                        @[ peripheral.identifier ]);
  XCTAssertEqual(completionCount, 1);
  XCTAssertEqualObjects(completionError.domain, GNCBLEErrorDomain);
  XCTAssertEqual(completionError.code, GNCBLEErrorGATTConnectionCancelled);

  // Nothing is left to cancel, and the completion handler is not called again.
  [medium cancelGATTConnectionToPeripheral:peripheral];
  [medium cancelAllGATTConnections];
  [self waitForMainQueue];

  XCTAssertEqual(fakeCentralManager.cancelledPeripheralIdentifiers.count, 1);
  XCTAssertEqual(completionCount, 1);
}

- (void)testCancelAllGATTConnections_skipsDisconnectedPeripheral {
  GNCFakeCentralManager *fakeCentralManager = [[GNCFakeCentralManager alloc] init];
  GNCBLEMedium *medium = [[GNCBLEMedium alloc] initWithCentralManager:fakeCentralManager
                                                    peripheralManager:nil
                                                                queue:dispatch_get_main_queue()];
  GNCFakePeripheral *peripheral = [[GNCFakePeripheral alloc] init];
  __block NSInteger disconnectionCount = 0;

  [medium connectToGATTServerForPeripheral:peripheral
      disconnectionHandler:^() {
        disconnectionCount++;
      }
      completionHandler:^(GNCBLEGATTClient *client, NSError *error) {
        XCTAssertNotNil(client);
      }];
  [self waitForMainQueue];

  [fakeCentralManager simulateCentralManagerDidDisconnectPeripheral:peripheral];
  XCTAssertEqual(disconnectionCount, 1);

  [medium cancelAllGATTConnections];
  [self waitForMainQueue];

  XCTAssertEqualObjects(fakeCentralManager.cancelledPeripheralIdentifiers, @[]);
}

- (void)testCancelAllGATTConnections_skipsPeripheralThatFailedToConnect {
  GNCFakeCentralManager *fakeCentralManager = [[GNCFakeCentralManager alloc] init];
  fakeCentralManager.didFailToConnectPeripheralError = [NSError errorWithDomain:@"fake"
                                                                           code:0
                                                                       userInfo:nil];
  GNCBLEMedium *medium = [[GNCBLEMedium alloc] initWithCentralManager:fakeCentralManager
                                                    peripheralManager:nil
                                                                queue:dispatch_get_main_queue()];
  GNCFakePeripheral *peripheral = [[GNCFakePeripheral alloc] init];
  __block NSInteger completionCount = 0;

  [medium connectToGATTServerForPeripheral:peripheral
                      disconnectionHandler:nil
                         completionHandler:^(GNCBLEGATTClient *client, NSError *error) {
                           XCTAssertNil(client);
                           XCTAssertNotNil(error);
                           completionCount++;
                         }];
  [self waitForMainQueue];
  XCTAssertEqual(completionCount, 1);

  [medium cancelAllGATTConnections];
  [self waitForMainQueue];

  XCTAssertEqualObjects(fakeCentralManager.cancelledPeripheralIdentifiers, @[]);
  XCTAssertEqual(completionCount, 1);
}

// Lets the main queue run for @c duration, so that blocks scheduled to run by then do.
- (void)waitOnMainQueueFor:(NSTimeInterval)duration {
  XCTestExpectation *expectation = [[XCTestExpectation alloc] initWithDescription:@"Delay."];
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(duration * NSEC_PER_SEC)),
                 dispatch_get_main_queue(), ^{
                   [expectation fulfill];
                 });
  [self waitForExpectations:@[ expectation ] timeout:duration + 3];
}

- (void)testConnectAfterCancel_waitsForCancelledAttemptToEnd {
  GNCFakeCentralManager *fakeCentralManager = [[GNCFakeCentralManager alloc] init];
  fakeCentralManager.leavesConnectionsPending = YES;
  fakeCentralManager.holdsTerminalEvents = YES;
  GNCBLEMedium *medium = [[GNCBLEMedium alloc] initWithCentralManager:fakeCentralManager
                                                    peripheralManager:nil
                                                                queue:dispatch_get_main_queue()];
  [medium setGATTCancellationSettleTimeout:kLongSettleTimeout];
  GNCFakePeripheral *peripheral = [[GNCFakePeripheral alloc] init];
  NSUUID *identifier = peripheral.identifier;
  __block NSInteger firstDisconnectionCount = 0;
  __block NSInteger secondCompletionCount = 0;
  __block NSInteger secondDisconnectionCount = 0;
  __block NSError *secondError = nil;

  // Attempt A times out and is cancelled. CoreBluetooth has not reported its end yet.
  [medium connectToGATTServerForPeripheral:peripheral
      disconnectionHandler:^() {
        firstDisconnectionCount++;
      }
      completionHandler:^(GNCBLEGATTClient *client, NSError *error) {
      }];
  [medium cancelGATTConnectionToPeripheral:peripheral];
  [self waitForMainQueue];
  XCTAssertEqual(fakeCentralManager.heldEventCount, 1);

  // Retry B for the same peripheral waits for A to end.
  [medium connectToGATTServerForPeripheral:peripheral
      disconnectionHandler:^() {
        secondDisconnectionCount++;
      }
      completionHandler:^(GNCBLEGATTClient *client, NSError *error) {
        XCTAssertNil(client);
        secondError = error;
        secondCompletionCount++;
      }];
  [self waitForMainQueue];
  XCTAssertEqualObjects(fakeCentralManager.connectionAttemptPeripheralIdentifiers, @[ identifier ]);

  // A's late disconnection ends A only. Then B starts.
  [fakeCentralManager deliverHeldEvents];
  XCTAssertEqual(firstDisconnectionCount, 1);
  XCTAssertEqual(secondDisconnectionCount, 0);
  XCTAssertEqual(secondCompletionCount, 0);
  XCTAssertEqualObjects(fakeCentralManager.connectionAttemptPeripheralIdentifiers,
                        (@[ identifier, identifier ]));

  // B is registered, so the next sweep releases it.
  [medium cancelAllGATTConnections];
  [self waitForMainQueue];
  XCTAssertEqualObjects(fakeCentralManager.cancelledPeripheralIdentifiers,
                        (@[ identifier, identifier ]));
  XCTAssertEqual(secondCompletionCount, 1);
  XCTAssertEqualObjects(secondError.domain, GNCBLEErrorDomain);
  XCTAssertEqual(secondError.code, GNCBLEErrorGATTConnectionCancelled);

  [fakeCentralManager deliverHeldEvents];
  XCTAssertEqual(secondDisconnectionCount, 1);
  XCTAssertEqual(firstDisconnectionCount, 1);
}

- (void)testConnectAfterCancel_startsAfterSettleTimeWhenCancelledAttemptNeverEnds {
  GNCFakeCentralManager *fakeCentralManager = [[GNCFakeCentralManager alloc] init];
  fakeCentralManager.leavesConnectionsPending = YES;
  fakeCentralManager.holdsTerminalEvents = YES;
  GNCBLEMedium *medium = [[GNCBLEMedium alloc] initWithCentralManager:fakeCentralManager
                                                    peripheralManager:nil
                                                                queue:dispatch_get_main_queue()];
  [medium setGATTCancellationSettleTimeout:kShortSettleTimeout];
  GNCFakePeripheral *peripheral = [[GNCFakePeripheral alloc] init];
  NSUUID *identifier = peripheral.identifier;
  __block NSInteger secondCompletionCount = 0;
  __block NSError *secondError = nil;

  [medium connectToGATTServerForPeripheral:peripheral
                      disconnectionHandler:nil
                         completionHandler:^(GNCBLEGATTClient *client, NSError *error) {
                         }];
  [medium cancelGATTConnectionToPeripheral:peripheral];
  [medium connectToGATTServerForPeripheral:peripheral
                      disconnectionHandler:nil
                         completionHandler:^(GNCBLEGATTClient *client, NSError *error) {
                           secondError = error;
                           secondCompletionCount++;
                         }];
  [self waitForMainQueue];
  XCTAssertEqualObjects(fakeCentralManager.connectionAttemptPeripheralIdentifiers, @[ identifier ]);

  // CoreBluetooth never reports the end of the cancelled attempt.
  [fakeCentralManager dropHeldEvents];
  [self waitOnMainQueueFor:kShortSettleWait];

  XCTAssertEqualObjects(fakeCentralManager.connectionAttemptPeripheralIdentifiers,
                        (@[ identifier, identifier ]));
  XCTAssertEqual(secondCompletionCount, 0);

  // B is registered, so the next sweep releases it.
  [medium cancelAllGATTConnections];
  [self waitForMainQueue];
  XCTAssertEqualObjects(fakeCentralManager.cancelledPeripheralIdentifiers,
                        (@[ identifier, identifier ]));
  XCTAssertEqual(secondCompletionCount, 1);
  XCTAssertEqual(secondError.code, GNCBLEErrorGATTConnectionCancelled);
}

- (void)testCancellationSettleTime_staleTimerDoesNotEndNewerCancellation {
  GNCFakeCentralManager *fakeCentralManager = [[GNCFakeCentralManager alloc] init];
  fakeCentralManager.leavesConnectionsPending = YES;
  fakeCentralManager.holdsTerminalEvents = YES;
  GNCBLEMedium *medium = [[GNCBLEMedium alloc] initWithCentralManager:fakeCentralManager
                                                    peripheralManager:nil
                                                                queue:dispatch_get_main_queue()];
  GNCFakePeripheral *peripheral = [[GNCFakePeripheral alloc] init];
  NSUUID *identifier = peripheral.identifier;
  __block NSInteger thirdCompletionCount = 0;

  // A is cancelled and ends at once, but the timer of its short settle time stays scheduled.
  [medium setGATTCancellationSettleTimeout:kShortSettleTimeout];
  [medium connectToGATTServerForPeripheral:peripheral
                      disconnectionHandler:nil
                         completionHandler:nil];
  [medium cancelGATTConnectionToPeripheral:peripheral];
  [self waitForMainQueue];
  [fakeCentralManager deliverHeldEvents];

  // B is cancelled with a long settle time, and C waits for B to end.
  [medium setGATTCancellationSettleTimeout:kLongSettleTimeout];
  [medium connectToGATTServerForPeripheral:peripheral
                      disconnectionHandler:nil
                         completionHandler:nil];
  [medium cancelGATTConnectionToPeripheral:peripheral];
  [medium connectToGATTServerForPeripheral:peripheral
                      disconnectionHandler:nil
                         completionHandler:^(GNCBLEGATTClient *client, NSError *error) {
                           thirdCompletionCount++;
                         }];
  [self waitForMainQueue];
  XCTAssertEqualObjects(fakeCentralManager.connectionAttemptPeripheralIdentifiers,
                        (@[ identifier, identifier ]));

  // A's timer fires now. It belongs to an older cancellation and must not end B's.
  [self waitOnMainQueueFor:kShortSettleWait];
  XCTAssertEqualObjects(fakeCentralManager.connectionAttemptPeripheralIdentifiers,
                        (@[ identifier, identifier ]));
  XCTAssertEqual(thirdCompletionCount, 0);

  // B's disconnection ends B, and C starts.
  [fakeCentralManager deliverHeldEvents];
  XCTAssertEqualObjects(fakeCentralManager.connectionAttemptPeripheralIdentifiers,
                        (@[ identifier, identifier, identifier ]));
  XCTAssertEqual(thirdCompletionCount, 0);
}

- (void)testConnectAfterCancel_newerRequestReplacesDeferredOneThatCompletesOnce {
  GNCFakeCentralManager *fakeCentralManager = [[GNCFakeCentralManager alloc] init];
  fakeCentralManager.leavesConnectionsPending = YES;
  fakeCentralManager.holdsTerminalEvents = YES;
  GNCBLEMedium *medium = [[GNCBLEMedium alloc] initWithCentralManager:fakeCentralManager
                                                    peripheralManager:nil
                                                                queue:dispatch_get_main_queue()];
  [medium setGATTCancellationSettleTimeout:kLongSettleTimeout];
  GNCFakePeripheral *peripheral = [[GNCFakePeripheral alloc] init];
  NSUUID *identifier = peripheral.identifier;
  __block NSInteger secondCompletionCount = 0;
  __block NSInteger secondDisconnectionCount = 0;
  __block NSError *secondError = nil;
  __block NSInteger thirdCompletionCount = 0;
  __block NSInteger thirdDisconnectionCount = 0;
  __block NSError *thirdError = nil;

  [medium connectToGATTServerForPeripheral:peripheral
                      disconnectionHandler:nil
                         completionHandler:nil];
  [medium cancelGATTConnectionToPeripheral:peripheral];
  [medium connectToGATTServerForPeripheral:peripheral
      disconnectionHandler:^() {
        secondDisconnectionCount++;
      }
      completionHandler:^(GNCBLEGATTClient *client, NSError *error) {
        XCTAssertNil(client);
        secondError = error;
        secondCompletionCount++;
      }];
  [medium connectToGATTServerForPeripheral:peripheral
      disconnectionHandler:^() {
        thirdDisconnectionCount++;
      }
      completionHandler:^(GNCBLEGATTClient *client, NSError *error) {
        XCTAssertNil(client);
        thirdError = error;
        thirdCompletionCount++;
      }];
  [self waitForMainQueue];

  // C replaced B, and B was answered with a cancellation.
  XCTAssertEqual(secondCompletionCount, 1);
  XCTAssertEqualObjects(secondError.domain, GNCBLEErrorDomain);
  XCTAssertEqual(secondError.code, GNCBLEErrorGATTConnectionCancelled);
  XCTAssertEqual(thirdCompletionCount, 0);
  XCTAssertEqualObjects(fakeCentralManager.connectionAttemptPeripheralIdentifiers, @[ identifier ]);

  // A ends, and only C starts.
  [fakeCentralManager deliverHeldEvents];
  XCTAssertEqualObjects(fakeCentralManager.connectionAttemptPeripheralIdentifiers,
                        (@[ identifier, identifier ]));

  [medium cancelAllGATTConnections];
  [self waitForMainQueue];
  [fakeCentralManager deliverHeldEvents];

  XCTAssertEqual(thirdCompletionCount, 1);
  XCTAssertEqual(thirdError.code, GNCBLEErrorGATTConnectionCancelled);
  XCTAssertEqual(thirdDisconnectionCount, 1);
  XCTAssertEqual(secondCompletionCount, 1);
  XCTAssertEqual(secondDisconnectionCount, 0);
}

- (void)testCancelAllGATTConnections_cancelsDeferredRequest {
  GNCFakeCentralManager *fakeCentralManager = [[GNCFakeCentralManager alloc] init];
  fakeCentralManager.leavesConnectionsPending = YES;
  fakeCentralManager.holdsTerminalEvents = YES;
  GNCBLEMedium *medium = [[GNCBLEMedium alloc] initWithCentralManager:fakeCentralManager
                                                    peripheralManager:nil
                                                                queue:dispatch_get_main_queue()];
  [medium setGATTCancellationSettleTimeout:kLongSettleTimeout];
  GNCFakePeripheral *peripheral = [[GNCFakePeripheral alloc] init];
  NSUUID *identifier = peripheral.identifier;
  __block NSInteger secondCompletionCount = 0;
  __block NSError *secondError = nil;

  [medium connectToGATTServerForPeripheral:peripheral
                      disconnectionHandler:nil
                         completionHandler:nil];
  [medium cancelGATTConnectionToPeripheral:peripheral];
  [medium connectToGATTServerForPeripheral:peripheral
                      disconnectionHandler:nil
                         completionHandler:^(GNCBLEGATTClient *client, NSError *error) {
                           secondError = error;
                           secondCompletionCount++;
                         }];
  [medium cancelAllGATTConnections];
  [self waitForMainQueue];

  // B is answered once, and never reaches CoreBluetooth, even after A ends.
  XCTAssertEqual(secondCompletionCount, 1);
  XCTAssertEqual(secondError.code, GNCBLEErrorGATTConnectionCancelled);
  [fakeCentralManager deliverHeldEvents];
  XCTAssertEqualObjects(fakeCentralManager.connectionAttemptPeripheralIdentifiers, @[ identifier ]);
  XCTAssertEqualObjects(fakeCentralManager.cancelledPeripheralIdentifiers, @[ identifier ]);
  XCTAssertEqual(secondCompletionCount, 1);
}

- (void)testFailedConnect_dropsDisconnectionHandler {
  GNCFakeCentralManager *fakeCentralManager = [[GNCFakeCentralManager alloc] init];
  fakeCentralManager.didFailToConnectPeripheralError = [NSError errorWithDomain:@"fake"
                                                                           code:0
                                                                       userInfo:nil];
  GNCBLEMedium *medium = [[GNCBLEMedium alloc] initWithCentralManager:fakeCentralManager
                                                    peripheralManager:nil
                                                                queue:dispatch_get_main_queue()];
  GNCFakePeripheral *peripheral = [[GNCFakePeripheral alloc] init];
  __block NSInteger completionCount = 0;
  __block NSInteger disconnectionCount = 0;
  __weak NSObject *weakCapture = nil;

  @autoreleasepool {
    NSObject *capture = [[NSObject alloc] init];
    weakCapture = capture;
    [medium connectToGATTServerForPeripheral:peripheral
        disconnectionHandler:^() {
          (void)capture;
          disconnectionCount++;
        }
        completionHandler:^(GNCBLEGATTClient *client, NSError *error) {
          XCTAssertNotNil(error);
          completionCount++;
        }];
  }
  [self waitForMainQueue];
  XCTAssertEqual(completionCount, 1);

  // The disconnection handler, and what it captured, are released.
  XCTAssertNil(weakCapture);
  [fakeCentralManager simulateCentralManagerDidDisconnectPeripheral:peripheral];
  XCTAssertEqual(disconnectionCount, 0);
}

- (void)testCancelAllGATTConnections_skipsSweepWhileL2CAPEnabled {
  GNCFakeCentralManager *fakeCentralManager = [[GNCFakeCentralManager alloc] init];
  GNCBLEMedium *medium = [[GNCBLEMedium alloc] initWithCentralManager:fakeCentralManager
                                                    peripheralManager:nil
                                                                queue:dispatch_get_main_queue()];
  GNCFakePeripheral *peripheral = [[GNCFakePeripheral alloc] init];

  [medium connectToGATTServerForPeripheral:peripheral
                      disconnectionHandler:nil
                         completionHandler:^(GNCBLEGATTClient *client, NSError *error) {
                           XCTAssertNotNil(client);
                         }];
  [self waitForMainQueue];

  // An L2CAP channel could be using the link.
  nearby::NearbyFlags::GetInstance().OverrideBoolFlagValue(
      nearby::connections::config_package_nearby::nearby_connections_feature::kEnableBleL2cap,
      true);
  [medium cancelAllGATTConnections];
  [self waitForMainQueue];
  XCTAssertEqualObjects(fakeCentralManager.cancelledPeripheralIdentifiers, @[]);

  nearby::NearbyFlags::GetInstance().OverrideBoolFlagValue(
      nearby::connections::config_package_nearby::nearby_connections_feature::kEnableBleL2cap,
      false);
  [medium cancelAllGATTConnections];
  [self waitForMainQueue];
  XCTAssertEqualObjects(fakeCentralManager.cancelledPeripheralIdentifiers,
                        @[ peripheral.identifier ]);
}

- (void)testRetrievePeripheralWithIdentifier_exists {
  for (NSNumber *enabled in @[ @NO, @YES ]) {
    nearby::NearbyFlags::GetInstance().OverrideBoolFlagValue(
        nearby::connections::config_package_nearby::nearby_connections_feature::
            kEnableSharedPeripheralManager,
        enabled.boolValue);
    GNCFakeCentralManager *fakeCentralManager = [[GNCFakeCentralManager alloc] init];
    GNCFakePeripheralManager *fakePeripheralManager = [[GNCFakePeripheralManager alloc] init];
    GNCBLEMedium *medium = [[GNCBLEMedium alloc] initWithCentralManager:fakeCentralManager
                                                      peripheralManager:fakePeripheralManager
                                                                  queue:dispatch_get_main_queue()];
    XCTAssertNotNil(
        [medium retrievePeripheralWithIdentifier:
                    [[NSUUID alloc] initWithUUIDString:@"11111111-1111-1111-1111-111111111111"]]);
  }
}

- (void)testRetrievePeripheralWithIdentifier_doesNotExist {
  for (NSNumber *enabled in @[ @NO, @YES ]) {
    nearby::NearbyFlags::GetInstance().OverrideBoolFlagValue(
        nearby::connections::config_package_nearby::nearby_connections_feature::
            kEnableSharedPeripheralManager,
        enabled.boolValue);
    GNCFakeCentralManager *fakeCentralManager = [[GNCFakeCentralManager alloc] init];
    GNCFakePeripheralManager *fakePeripheralManager = [[GNCFakePeripheralManager alloc] init];
    GNCBLEMedium *medium = [[GNCBLEMedium alloc] initWithCentralManager:fakeCentralManager
                                                      peripheralManager:fakePeripheralManager
                                                                  queue:dispatch_get_main_queue()];
    XCTAssertNil(
        [medium retrievePeripheralWithIdentifier:
                    [[NSUUID alloc] initWithUUIDString:@"11111111-1111-1111-1111-111111111112"]]);
  }
}

@end
