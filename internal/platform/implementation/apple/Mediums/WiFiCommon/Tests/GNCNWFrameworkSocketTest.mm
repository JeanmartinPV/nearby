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

#import "internal/platform/implementation/apple/Mediums/WiFiCommon/GNCNWFrameworkSocket.h"

#import <Network/Network.h>
#import <XCTest/XCTest.h>

#include <optional>
#include <string>

#import "internal/platform/implementation/apple/Mediums/WiFiCommon/Tests/GNCFakeNWConnection.h"

NS_ASSUME_NONNULL_BEGIN

@interface GNCNWFrameworkSocketTests : XCTestCase
@end

@implementation GNCNWFrameworkSocketTests {
  GNCFakeNWConnection *_fakeConnection;
  GNCNWFrameworkSocket *_socket;
}

- (void)setUp {
  [super setUp];
  _fakeConnection = [[GNCFakeNWConnection alloc] init];
  _socket = [[GNCNWFrameworkSocket alloc] initWithConnection:_fakeConnection];
}

- (void)tearDown {
  _socket = nil;
  _fakeConnection = nil;
  [super tearDown];
}

/** Runs a blocking request that the framework holds, fails the connection and expects a return. */
- (void)assertReturnsWhenConnectionFails:(void (^)(GNCNWFrameworkSocket *socket))request {
  _fakeConnection.holdRequestsUntilCancel = YES;
  GNCNWFrameworkSocket *socket = _socket;
  XCTestExpectation *returned = [self expectationWithDescription:@"The request returned."];
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
    request(socket);
    [returned fulfill];
  });
  NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:2];
  while (_fakeConnection.heldRequestCount == 0 && deadline.timeIntervalSinceNow > 0) {
    [NSThread sleepForTimeInterval:0.005];
  }
  XCTAssertEqual(_fakeConnection.heldRequestCount, 1u);

  _fakeConnection.stateChangedHandler(nw_connection_state_failed, nil);

  // Well below the 5 seconds of kConnectionWriteTimeout.
  [self waitForExpectations:@[ returned ] timeout:1];
  XCTAssertTrue(_fakeConnection.cancelCalled);
}

- (void)testInit {
  XCTAssertNotNil(_socket);
}

- (void)testReadMaxLength_Success {
  NSError *error = nil;
  NSString *testString = @"testData";
  NSData *testData = [testString dataUsingEncoding:NSUTF8StringEncoding];
  _fakeConnection.dataToReceive = (dispatch_data_t)testData;

  NSData *receivedData = [_socket readMaxLength:testData.length error:&error];

  XCTAssertEqualObjects(receivedData, testData);
  XCTAssertNil(error);
}

- (void)testReadMaxLength_Error {
  NSError *error = nil;
  _fakeConnection.simulateReceiveFailure = YES;

  NSData *receivedData = [_socket readMaxLength:10 error:&error];

  XCTAssertNil(receivedData);
  XCTAssertNil(error);  // Fake doesn't produce an NSError
}

- (void)testReadMaxLength_Zero {
  NSError *error = nil;
  NSData *receivedData = [_socket readMaxLength:0 error:&error];

  XCTAssertNil(receivedData);
  XCTAssertNil(error);
}

- (void)testReadStringWithMaxLength_Success {
  NSError *error = nil;
  NSString *testString = @"testData";
  NSData *testData = [testString dataUsingEncoding:NSUTF8StringEncoding];
  dispatch_data_t dispatchData = dispatch_data_create(testData.bytes, testData.length, dispatch_get_main_queue(), ^{});
  _fakeConnection.dataToReceive = dispatchData;

  std::optional<std::string> receivedString = [_socket readStringWithMaxLength:testData.length error:&error];

  XCTAssertTrue(receivedString.has_value());
  XCTAssertEqualObjects(@(receivedString.value().c_str()), testString);
  XCTAssertNil(error);
}

- (void)testReadStringWithMaxLength_Error {
  NSError *error = nil;
  _fakeConnection.simulateReceiveFailure = YES;

  std::optional<std::string> receivedString = [_socket readStringWithMaxLength:10 error:&error];

  XCTAssertFalse(receivedString.has_value());
  XCTAssertNil(error);  // Fake doesn't produce an NSError
}

- (void)testReadStringWithMaxLength_Zero {
  NSError *error = nil;
  std::optional<std::string> receivedString = [_socket readStringWithMaxLength:0 error:&error];

  XCTAssertFalse(receivedString.has_value());
  XCTAssertNil(error);
}

- (void)testWrite_Success {
  NSError *error = nil;
  NSString *testString = @"testData";
  NSData *testData = [testString dataUsingEncoding:NSUTF8StringEncoding];

  BOOL result = [_socket write:testData error:&error];

  XCTAssertTrue(result);
  XCTAssertNil(error);
}

- (void)testWrite_Error {
  NSError *error = nil;
  NSString *testString = @"testData";
  NSData *testData = [testString dataUsingEncoding:NSUTF8StringEncoding];
  _fakeConnection.simulateSendFailure = YES;

  BOOL result = [_socket write:testData error:&error];

  XCTAssertFalse(result);
}

- (void)testWriteBytes_Success {
  NSError *error = nil;
  NSString *testString = @"testData";
  NSData *testData = [testString dataUsingEncoding:NSUTF8StringEncoding];

  BOOL result = [_socket writeBytes:testData.bytes length:testData.length error:&error];

  XCTAssertTrue(result);
  XCTAssertNil(error);
}

- (void)testWriteBytes_Error {
  NSError *error = nil;
  NSString *testString = @"testData";
  NSData *testData = [testString dataUsingEncoding:NSUTF8StringEncoding];
  _fakeConnection.simulateSendFailure = YES;

  BOOL result = [_socket writeBytes:testData.bytes length:testData.length error:&error];

  XCTAssertFalse(result);
}

// Network.framework does not complete a send that it accepted while the connection was failing
// until the connection is cancelled. The socket must not wait for its write timeout in that case.
- (void)testWriteBytes_ReturnsWhenConnectionFails {
  [self assertReturnsWhenConnectionFails:^(GNCNWFrameworkSocket *socket) {
    [socket writeBytes:"test" length:4 error:nil];
  }];
}

- (void)testWrite_ReturnsWhenConnectionFails {
  [self assertReturnsWhenConnectionFails:^(GNCNWFrameworkSocket *socket) {
    [socket write:[NSData dataWithBytes:"test" length:4] error:nil];
  }];
}

- (void)testReadStringWithMaxLength_ReturnsWhenConnectionFails {
  [self assertReturnsWhenConnectionFails:^(GNCNWFrameworkSocket *socket) {
    [socket readStringWithMaxLength:4 error:nil];
  }];
}

- (void)testOtherStatesDoNotCancelTheConnection {
  for (nw_connection_state_t state :
       {nw_connection_state_waiting, nw_connection_state_preparing, nw_connection_state_ready,
        nw_connection_state_cancelled}) {
    _fakeConnection.stateChangedHandler(state, nil);
  }

  XCTAssertFalse(_fakeConnection.cancelCalled);
}

- (void)testClose {
  XCTAssertFalse(_fakeConnection.cancelCalled);
  [_socket close];
  XCTAssertTrue(_fakeConnection.cancelCalled);
  // Also test that subsequent operations fail
  NSError *error = nil;
  XCTAssertNil([_socket readMaxLength:10 error:&error]);
  XCTAssertFalse([_socket write:[NSData data] error:&error]);
  XCTAssertFalse([_socket writeBytes:"test" length:4 error:&error]);
}

@end

NS_ASSUME_NONNULL_END
