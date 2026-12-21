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

#import "internal/platform/implementation/apple/Flags/GNCFeatureFlags.h"
#import "internal/platform/implementation/apple/Log/GNCLogger.h"
#import "internal/platform/implementation/apple/Mediums/BLE/GNCBLEError.h"
#import "internal/platform/implementation/apple/Mediums/BLE/GNCBLEGATTClient.h"
#import "internal/platform/implementation/apple/Mediums/BLE/GNCBLEGATTServer.h"
#import "internal/platform/implementation/apple/Mediums/BLE/GNCBLEL2CAPServer.h"
#import "internal/platform/implementation/apple/Mediums/BLE/GNCCentralManager.h"
#import "internal/platform/implementation/apple/Mediums/BLE/GNCPeripheral.h"
#import "internal/platform/implementation/apple/Mediums/BLE/GNCPeripheralManagerMultiplexer.h"
#import "internal/platform/implementation/apple/Mediums/BLE/NSData+GNCBase85.h"
#import "internal/platform/implementation/apple/Mediums/BLE/NSData+GNCWebSafeBase64.h"

NS_ASSUME_NONNULL_BEGIN

static char *const kBLEMediumQueueLabel = "com.nearby.GNCBLEMedium";
// TODO: b/762454867 - Make this a flag.
static const NSTimeInterval kPeripheralConnectTimeout = 10.0;  // 10 seconds timeout
static const NSTimeInterval kStopTimeout = 5.0;
// How long a cancelled GATT connection attempt may take to end. CoreBluetooth reports the
// disconnection of a connected peripheral, but may report nothing for a cancelled pending
// connection.
static const NSTimeInterval kGATTCancellationSettleTimeout = 2.0;

static NSError *AlreadyScanningError() {
  return [NSError errorWithDomain:GNCBLEErrorDomain code:GNCBLEErrorAlreadyScanning userInfo:nil];
}

static NSError *GATTConnectionCancelledError() {
  return [NSError errorWithDomain:GNCBLEErrorDomain
                             code:GNCBLEErrorGATTConnectionCancelled
                         userInfo:nil];
}

/** A GATT connection request waiting for a cancelled attempt to the same peripheral to end. */
@interface GNCDeferredGATTConnection : NSObject
@property(nonatomic, readonly) id<GNCPeripheral> peripheral;
@property(nonatomic, readonly, copy, nullable) GNCGATTDisconnectionHandler disconnectionHandler;
@property(nonatomic, readonly, copy, nullable) GNCGATTConnectionCompletionHandler completionHandler;

- (instancetype)initWithPeripheral:(id<GNCPeripheral>)peripheral
              disconnectionHandler:(nullable GNCGATTDisconnectionHandler)disconnectionHandler
                 completionHandler:(nullable GNCGATTConnectionCompletionHandler)completionHandler;
@end

@implementation GNCDeferredGATTConnection

- (instancetype)initWithPeripheral:(id<GNCPeripheral>)peripheral
              disconnectionHandler:(nullable GNCGATTDisconnectionHandler)disconnectionHandler
                 completionHandler:(nullable GNCGATTConnectionCompletionHandler)completionHandler {
  self = [super init];
  if (self) {
    _peripheral = peripheral;
    _disconnectionHandler = [disconnectionHandler copy];
    _completionHandler = [completionHandler copy];
  }
  return self;
}

@end

@interface GNCBLEMedium () <GNCCentralManagerDelegate, CBCentralManagerDelegate>
- (instancetype)initWithCentralManager:(id<GNCCentralManager>)centralManager
                     peripheralManager:(nullable id<GNCPeripheralManager>)peripheralManager
                                 queue:(dispatch_queue_t)queue;
@end

@implementation GNCBLEMedium {
  dispatch_queue_t _queue;
  id<GNCCentralManager> _centralManager;
  id<GNCPeripheralManager> _peripheralManager;
  GNCPeripheralManagerMultiplexer *_multiplexer;

  // The active GATT server, or @nil if one hasn't been started yet.
  GNCBLEGATTServer *_server;

  // The active L2CAP server, or @nil if one hasn't been started yet.
  GNCBLEL2CAPServer *_l2capServer;

  // The active L2CAP client, or @nil if one hasn't been started yet.
  GNCBLEL2CAPClient *_l2capClient;

  // The PSM number of the remote peripheral's L2CAP server.
  uint16_t _l2capPSM;

  // The services that is being actively scanned for.
  NSMutableArray<CBUUID *> *_scanningServiceUUIDs;

  // The handler called when an advertisement for the service represented by @c _serviceUUID has
  // been discovered. This will be called continuously, until the peripheral disappears.
  GNCAdvertisementFoundHandler _advertisementFoundHandler;

  // A peripheral to connection completion handler map. Used to track connection attempts. When a
  // connection attempt has succeeded or failed, the completion handler is called and removed from
  // the map.
  NSMutableDictionary<NSUUID *, GNCGATTConnectionCompletionHandler>
      *_gattConnectionCompletionHandlers;

  // A peripheral to disconnection handler map. Used to track when a peripheral becomes
  // disconnected. Once disconnected, the disconnection handler is called and removed from the map.
  NSMutableDictionary<NSUUID *, GNCGATTDisconnectionHandler> *_gattDisconnectionHandlers;

  // The peripherals this medium is connected or connecting to through
  // @c connectToGATTServerForPeripheral:disconnectionHandler:completionHandler:, keyed by
  // identifier. An entry is removed when the peripheral disconnects, fails to connect, or its
  // connection is cancelled. Used to release links that no caller owns anymore.
  NSMutableDictionary<NSUUID *, id<GNCPeripheral>> *_gattPeripherals;

  // The peripherals whose GATT connection this medium cancelled and whose cancelled attempt has not
  // ended yet, keyed by identifier. The attempt ends when CoreBluetooth reports a disconnection or a
  // connection failure, or after @c _gattCancellationSettleTimeout. The value is a generation that
  // tells this cancellation from a later one of the same peripheral.
  NSMutableDictionary<NSUUID *, NSNumber *> *_cancellingGATTGenerations;

  // The last generation stored in @c _cancellingGATTGenerations.
  NSUInteger _lastGATTCancellationGeneration;

  // The newest connection request to a peripheral in @c _cancellingGATTGenerations, keyed by
  // identifier. Started once the cancelled attempt ends, so that the attempt's late events cannot
  // reach it.
  NSMutableDictionary<NSUUID *, GNCDeferredGATTConnection *> *_deferredGATTConnections;

  // How long a cancelled attempt may go without a terminal event before it is considered ended.
  NSTimeInterval _gattCancellationSettleTimeout;

  // A peripheral to L2CAP stream completion handler map. Used to track L2CAP stream attempts. When
  // a L2CAP stream attempt has succeeded or failed, the completion handler is called and removed
  // from the map.
  NSMutableDictionary<NSUUID *, GNCOpenL2CAPStreamCompletionHandler>
      *_l2capStreamCompletionHandlers;

  // The block to call when the BLE connection times out.
  dispatch_block_t _connectionTimeoutBlock;
}

- (instancetype)init {
  dispatch_queue_t queue = dispatch_queue_create(kBLEMediumQueueLabel, DISPATCH_QUEUE_SERIAL);
  CBCentralManager *centralManager =
      [[CBCentralManager alloc] initWithDelegate:nil
                                           queue:queue
                                         options:@{CBCentralManagerOptionShowPowerAlertKey : @NO}];
  CBPeripheralManager *peripheralManager =
      [[CBPeripheralManager alloc] initWithDelegate:nil
                                              queue:queue
                                            options:@{CBPeripheralManagerOptionShowPowerAlertKey : @NO}];
  return [self initWithCentralManager:centralManager
                    peripheralManager:peripheralManager
                                queue:queue];
}

// This is private and should only be used for tests. The provided central manager must call
// delegate methods on the main queue.
- (instancetype)initWithCentralManager:(id<GNCCentralManager>)centralManager
                     peripheralManager:(nullable id<GNCPeripheralManager>)peripheralManager
                                 queue:(dispatch_queue_t)queue {
  self = [super init];
  if (self) {
    _queue = queue;
    _centralManager = centralManager;
    _centralManager.centralDelegate = self;
    _peripheralManager = peripheralManager;
    if (GNCFeatureFlags.sharedPeripheralManagerEnabled && _peripheralManager) {
      _multiplexer = [[GNCPeripheralManagerMultiplexer alloc] initWithCallbackQueue:_queue];
      _peripheralManager.peripheralDelegate = _multiplexer;
    }
    _gattConnectionCompletionHandlers = [NSMutableDictionary dictionary];
    _gattDisconnectionHandlers = [NSMutableDictionary dictionary];
    _gattPeripherals = [NSMutableDictionary dictionary];
    _cancellingGATTGenerations = [NSMutableDictionary dictionary];
    _deferredGATTConnections = [NSMutableDictionary dictionary];
    _gattCancellationSettleTimeout = kGATTCancellationSettleTimeout;
    _scanningServiceUUIDs = [NSMutableArray array];
    _l2capStreamCompletionHandlers = [NSMutableDictionary dictionary];
    _l2capPSM = 0;
  }
  return self;
}

- (void)stop {
  dispatch_semaphore_t semaphore = dispatch_semaphore_create(0);
  dispatch_async(_queue, ^{
    [self cancelConnectionTimeout];
    dispatch_semaphore_signal(semaphore);
  });
  dispatch_time_t timeout =
      dispatch_time(DISPATCH_TIME_NOW, kStopTimeout * NSEC_PER_SEC);  // 5 seconds timeout
  if (dispatch_semaphore_wait(semaphore, timeout) != 0) {
    GNCLoggerError(@"GNCBLEMedium stop timeout.");
  }
}

- (nullable CBPeripheral *)retrievePeripheralWithIdentifier:(NSUUID *)identifier {
  NSAssert(_centralManager, @"CBCentralManager not created.");
  NSAssert(identifier, @"Should have an identifier, self: %@", self);

  NSArray<CBPeripheral *> *peripherals =
      [_centralManager retrievePeripheralsWithIdentifiers:@[ identifier ]];

  for (CBPeripheral *peripheral in peripherals) {
    if ([peripheral.identifier isEqual:identifier]) {
      return peripheral;
    }
  }

  return nil;
}

- (BOOL)supportsExtendedAdvertisements {
  // TODO(b/294736083): CoreBluetooth doesn't support actually advertising any extensions, however
  // some devices can scan for them if the feature is available. If we return @c YES from this
  // method, we would be enabling advertising extensions (which won't work), so we must return @c NO
  // until we add support for a new method to check only if extended scans are supported.
  return NO;
}

- (void)dealloc {
  [_centralManager stopScan];
  _centralManager.centralDelegate = nil;

  [_peripheralManager stopAdvertising];
  _peripheralManager.peripheralDelegate = nil;
}

- (void)startAdvertisingData:(NSDictionary<CBUUID *, NSData *> *)serviceData
           completionHandler:(nullable GNCStartAdvertisingCompletionHandler)completionHandler {
  dispatch_async(_queue, ^{
    if (!_server) {
      if (GNCFeatureFlags.sharedPeripheralManagerEnabled) {
        _server = [[GNCBLEGATTServer alloc] initWithPeripheralManager:_peripheralManager
                                                                queue:_queue];
        [_multiplexer addListener:_server];
      } else {
        // In legacy mode, we pass nil (or a separate manager) and do NOT add to multiplexer.
        // GNCBLEGATTServer will create its own internal manager.
        _server = [[GNCBLEGATTServer alloc] initWithPeripheralManager:nil queue:nil];
      }
    }
    [_server startAdvertisingData:serviceData completionHandler:completionHandler];
  });
}

- (void)stopAdvertisingWithCompletionHandler:
    (nullable GNCStopAdvertisingCompletionHandler)completionHandler {
  dispatch_async(_queue, ^{
    if (!_server) {
      if (completionHandler) {
        completionHandler(nil);
      }
      return;
    }
    [_server stopAdvertisingWithCompletionHandler:completionHandler];
  });
}

- (void)startScanningForService:(CBUUID *)serviceUUID
      advertisementFoundHandler:(GNCAdvertisementFoundHandler)advertisementFoundHandler
              completionHandler:(nullable GNCStartScanningCompletionHandler)completionHandler {
  [self startScanningForMultipleServices:@[ serviceUUID ]
               advertisementFoundHandler:advertisementFoundHandler
                       completionHandler:completionHandler];
}

- (void)startScanningForMultipleServices:(NSArray<CBUUID *> *)serviceUUIDs
               advertisementFoundHandler:(GNCAdvertisementFoundHandler)advertisementFoundHandler
                       completionHandler:
                           (nullable GNCStartScanningCompletionHandler)completionHandler {
  dispatch_async(_queue, ^{
    if (_scanningServiceUUIDs.count > 0) {
      if (completionHandler) {
        completionHandler(AlreadyScanningError());
      }
      return;
    }

    [_scanningServiceUUIDs addObjectsFromArray:serviceUUIDs];
    _advertisementFoundHandler = advertisementFoundHandler;

    [self updateScanningState];
    if (completionHandler) {
      completionHandler(nil);
    }
  });
}

- (void)stopScanningWithCompletionHandler:
    (nullable GNCStopScanningCompletionHandler)completionHandler {
  dispatch_async(_queue, ^{
    [_scanningServiceUUIDs removeAllObjects];
    _advertisementFoundHandler = nil;
    [_centralManager stopScan];
    if (completionHandler) {
      completionHandler(nil);
    }
  });
}

- (void)resumeMediumScanning:(nullable GNCStartScanningCompletionHandler)completionHandler {
  dispatch_async(_queue, ^{
    [self updateScanningState];
    if (completionHandler) {
      completionHandler(nil);
    }
  });
}

- (void)startGATTServerWithCompletionHandler:
    (nullable GNCGATTServerCompletionHandler)completionHandler {
  dispatch_async(_queue, ^{
    if (!_server) {
      if (GNCFeatureFlags.sharedPeripheralManagerEnabled) {
        _server = [[GNCBLEGATTServer alloc] initWithPeripheralManager:_peripheralManager
                                                                queue:_queue];
        [_multiplexer addListener:_server];
      } else {
        _server = [[GNCBLEGATTServer alloc] initWithPeripheralManager:nil queue:nil];
      }
    }
    if (completionHandler) {
      completionHandler(_server, nil);
    }
  });
}

- (void)connectToGATTServerForPeripheral:(id<GNCPeripheral>)remotePeripheral
                    disconnectionHandler:(nullable GNCGATTDisconnectionHandler)disconnectionHandler
                       completionHandler:
                           (nullable GNCGATTConnectionCompletionHandler)completionHandler {
  __weak __typeof__(self) weakSelf = self;
  dispatch_async(_queue, ^{
    __strong __typeof__(self) strongSelf = weakSelf;
    if (!strongSelf) {
      GNCLoggerDebug(@"GNCBLEMedium instance no longer exists when connect to gatt server.");
      return;
    }
    [strongSelf internalConnectToGATTServerForPeripheral:remotePeripheral
                                    disconnectionHandler:disconnectionHandler
                                       completionHandler:completionHandler];
  });
}

- (void)cancelGATTConnectionToPeripheral:(id<GNCPeripheral>)remotePeripheral {
  NSUUID *identifier = remotePeripheral.identifier;
  __weak __typeof__(self) weakSelf = self;
  dispatch_async(_queue, ^{
    __strong __typeof__(self) strongSelf = weakSelf;
    if (!strongSelf) {
      GNCLoggerDebug(@"GNCBLEMedium instance no longer exists when cancel gatt connection.");
      return;
    }
    [strongSelf internalCancelGATTConnectionWithIdentifier:identifier];
  });
}

- (void)cancelAllGATTConnections {
  // An L2CAP channel to a peripheral runs over the same link as the GATT connection that read its
  // advertisement, and this medium does not track which links carry one. Sweeping could cut an
  // active channel, so it is skipped while L2CAP is enabled.
  if (GNCFeatureFlags.bleL2capEnabled) {
    return;
  }
  __weak __typeof__(self) weakSelf = self;
  dispatch_async(_queue, ^{
    __strong __typeof__(self) strongSelf = weakSelf;
    if (!strongSelf) {
      GNCLoggerDebug(@"GNCBLEMedium instance no longer exists when cancel all gatt connections.");
      return;
    }
    // Iterate over a copy: each cancellation removes its entry from the maps.
    NSArray<NSUUID *> *identifiers = [strongSelf->_gattPeripherals.allKeys
        arrayByAddingObjectsFromArray:strongSelf->_deferredGATTConnections.allKeys];
    for (NSUUID *identifier in identifiers) {
      [strongSelf internalCancelGATTConnectionWithIdentifier:identifier];
    }
  });
}

- (void)openL2CAPServerWithPSMPublishedCompletionHandler:
            (GNCOpenL2CAPServerPSMPublishedCompletionHandler)psmPublishedCompletionHandler
                          channelOpenedCompletionHandler:
                              (GNCOpenL2CAPServerChannelOpendCompletionHandler)
                                  channelOpenedCompletionHandler
                                       peripheralManager:
                                           (nullable id<GNCPeripheralManager>)peripheralManager {
  dispatch_async(_queue, ^{
    if (!_l2capServer) {
      if (GNCFeatureFlags.sharedPeripheralManagerEnabled) {
        _l2capServer = [[GNCBLEL2CAPServer alloc]
            initWithPeripheralManager:peripheralManager ?: _peripheralManager
                                queue:peripheralManager ? dispatch_get_main_queue() : _queue];
        // Only add to multiplexer if we are using the internal shared manager.
        // If a specific manager was passed in (e.g. for testing?), we might still need logic here.
        // But typically `peripheralManager` is nil in prod.
        if (peripheralManager == nil || peripheralManager == _peripheralManager) {
          [_multiplexer addListener:_l2capServer];
        }
      } else {
        // Legacy mode
        _l2capServer = [[GNCBLEL2CAPServer alloc]
            initWithPeripheralManager:peripheralManager  // Likely nil, so Server creates new one
                                queue:peripheralManager ? dispatch_get_main_queue() : nil];
      }
    }
    [_l2capServer
        startListeningChannelWithPSMPublishedCompletionHandler:psmPublishedCompletionHandler
                                channelOpenedCompletionHandler:channelOpenedCompletionHandler];
  });
}

- (void)openL2CAPChannelWithPSM:(uint16_t)psm
                     peripheral:(id<GNCPeripheral>)remotePeripheral
              completionHandler:(nullable GNCOpenL2CAPStreamCompletionHandler)completionHandler {
  __weak __typeof__(self) weakSelf = self;
  dispatch_async(_queue, ^{
    __strong __typeof__(self) strongSelf = weakSelf;
    if (!strongSelf) {
      GNCLoggerDebug(@"GNCBLEMedium instance no longer exists when open L2CAP channel.");
      return;
    }
    if (!strongSelf->_l2capClient) {
      strongSelf->_l2capClient = [[GNCBLEL2CAPClient alloc]
          initWithRequestDisconnectionHandler:^(id<GNCPeripheral> _Nonnull peripheral) {
            dispatch_async(_queue, ^{
              [_centralManager cancelPeripheralConnection:remotePeripheral];
            });
          }];
    }
    strongSelf->_l2capStreamCompletionHandlers[remotePeripheral.identifier] = completionHandler;
    strongSelf->_l2capPSM = psm;
    // There is a Core Bluetooth problem: Either -didConnectPeripheral or
    // -didFailToConnectPeripheral should be called at this point, but sometimes neither is
    // called.
    // TODO: b/419127415 - Investigate the root cause of this problem.
    [strongSelf connectToPeripheral:remotePeripheral
        withTimeout:kPeripheralConnectTimeout
        options:@{}
        timeoutCallback:^(NSError *error) {
          if (completionHandler) {
            completionHandler(nil, error);
          }
        }];
  });
}

// This is private and should only be used for tests. The provided L2CAP client must call
// delegate methods on the main queue.
- (void)setL2CAPClient:(GNCBLEL2CAPClient *)l2capClient {
  _l2capClient = l2capClient;
}

// This is private and should only be used for tests.
- (void)setGATTCancellationSettleTimeout:(NSTimeInterval)timeout {
  _gattCancellationSettleTimeout = timeout;
}

#pragma mark - Internal

- (void)updateScanningState {
  dispatch_assert_queue(_queue);
  // Scanning can only be done when powered on and must be restarted if bluetooth is turned off
  // then back on. This will be called anytime the central manager's state changes, so
  // @c scanForPeripheralsWithServices:options: will be called anytime state transitions back to
  // powered on.
  if (_centralManager.state == CBManagerStatePoweredOn && _scanningServiceUUIDs.count > 0) {
    // Stop scanning just in case something outside of this class is already scanning.
    [_centralManager stopScan];
    [_centralManager
        scanForPeripheralsWithServices:_scanningServiceUUIDs
                               // Nearby relies on the existence of an advertisement for endpoint
                               // discovery/lost events, so we must set this key to keep the stream
                               // of duplicate delegate events flowing. This has adverse effect on
                               // battery life, but currently necessary.
                               options:@{CBCentralManagerScanOptionAllowDuplicatesKey : @YES}];
  }
}

- (NSDictionary<CBUUID *, NSData *> *)decodeAdvertisementData:
    (NSDictionary<NSString *, id> *)advertisementData {
  dispatch_assert_queue(_queue);
  // If service data is available, return it directly.
  NSDictionary<CBUUID *, NSData *> *serviceData =
      advertisementData[CBAdvertisementDataServiceDataKey];
  if (serviceData) {
    return serviceData;
  }

  // Apple devices don't support advertising service data, so Apple devices advertise a base64
  // encoded local name, while other devices advertise service data. Here we attempt to reconstruct
  // service data by decoding the local name. If successful, this is possibly a Nearby advertisement
  // on an Apple device.
  NSString *localName = advertisementData[CBAdvertisementDataLocalNameKey];
  if (!localName) {
    return @{};
  }

  NSData *data = GNCFeatureFlags.dctEnabled
                     ? [[NSData alloc] initWithBase85EncodedString:localName]
                     : [[NSData alloc] initWithWebSafeBase64EncodedString:localName];

  // A Nearby Apple advertisement should only have a single service, so simply grab the first one if
  // it exists.
  NSArray<CBUUID *> *serviceUUIDs = advertisementData[CBAdvertisementDataServiceUUIDsKey];
  CBUUID *serviceUUID = serviceUUIDs.firstObject;
  if (data && serviceUUID) {
    return @{serviceUUID : data};
  }

  return @{};
}

- (void)connectToPeripheral:(id<GNCPeripheral>)peripheral
                withTimeout:(NSTimeInterval)timeout
                    options:(nullable NSDictionary<NSString *, id> *)options
            timeoutCallback:(void (^)(NSError *))callback {
  dispatch_assert_queue(_queue);
  [self cancelConnectionTimeout];
  __weak __typeof__(self) weakSelf = self;
  _connectionTimeoutBlock = dispatch_block_create(0, ^{
    __strong __typeof__(self) strongSelf = weakSelf;
    if (!strongSelf) {
      return;
    }
    strongSelf->_connectionTimeoutBlock = nil;

    // Perform timeout actions
    if (callback) {
      callback([NSError errorWithDomain:GNCBLEErrorDomain
                                   code:GNCBLEErrorBlePerperipheralConnectionTimeout
                               userInfo:nil]);
    }
  });

  if (_connectionTimeoutBlock) {
    dispatch_time_t delay = dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timeout * NSEC_PER_SEC));
    dispatch_after(delay, _queue, _connectionTimeoutBlock);
  }

  [_centralManager connectPeripheral:peripheral options:options];
}

- (void)cancelConnectionTimeout {
  dispatch_assert_queue(_queue);
  if (_connectionTimeoutBlock) {
    dispatch_block_cancel(_connectionTimeoutBlock);
    _connectionTimeoutBlock = nil;
  }
}

- (void)internalConnectToGATTServerForPeripheral:(id<GNCPeripheral>)remotePeripheral
                            disconnectionHandler:
                                (nullable GNCGATTDisconnectionHandler)disconnectionHandler
                               completionHandler:
                                   (nullable GNCGATTConnectionCompletionHandler)completionHandler {
  dispatch_assert_queue(_queue);
  NSUUID *identifier = remotePeripheral.identifier;

  // CoreBluetooth reports events by peripheral only, so a late event of a cancelled attempt would
  // land on this request's entries. Wait for that attempt to end, keeping only the newest request.
  if (_cancellingGATTGenerations[identifier]) {
    GNCLoggerInfo(@"Deferring GATT connection to peripheral %@ until its cancelled attempt ends.",
                  identifier);
    [self cancelDeferredGATTConnectionWithIdentifier:identifier];
    _deferredGATTConnections[identifier] =
        [[GNCDeferredGATTConnection alloc] initWithPeripheral:remotePeripheral
                                         disconnectionHandler:disconnectionHandler
                                            completionHandler:completionHandler];
    return;
  }

  _gattDisconnectionHandlers[identifier] = disconnectionHandler;
  _gattConnectionCompletionHandlers[identifier] = completionHandler;
  _gattPeripherals[identifier] = remotePeripheral;
  _l2capPSM = 0;
  if (GNCFeatureFlags.bleL2capEnabled) {
    __weak __typeof__(self) weakSelf = self;
    [self connectToPeripheral:remotePeripheral
                  withTimeout:kPeripheralConnectTimeout
                      options:@{}
              timeoutCallback:^(NSError *error) {
                // Take the handler out of the map so that a later connection event or a
                // cancellation cannot call it a second time.
                __strong __typeof__(self) timeoutSelf = weakSelf;
                if (!timeoutSelf) {
                  return;
                }
                GNCGATTConnectionCompletionHandler handler =
                    timeoutSelf->_gattConnectionCompletionHandlers[identifier];
                timeoutSelf->_gattConnectionCompletionHandlers[identifier] = nil;
                if (handler) {
                  handler(nil, error);
                }
              }];
  } else {
    [_centralManager connectPeripheral:remotePeripheral options:@{}];
  }
}

- (void)internalCancelGATTConnectionWithIdentifier:(NSUUID *)identifier {
  dispatch_assert_queue(_queue);
  // A request still waiting for an earlier cancelled attempt never reached CoreBluetooth.
  [self cancelDeferredGATTConnectionWithIdentifier:identifier];

  id<GNCPeripheral> peripheral = _gattPeripherals[identifier];
  if (!peripheral) {
    return;
  }
  [_gattPeripherals removeObjectForKey:identifier];

  // A connection attempt that has not completed yet is answered here, once. The disconnection
  // handler stays in its map: CoreBluetooth reports the disconnection and that consumes it.
  GNCGATTConnectionCompletionHandler handler = _gattConnectionCompletionHandlers[identifier];
  _gattConnectionCompletionHandlers[identifier] = nil;

  // Mark the attempt as cancelling before CoreBluetooth can report its end. If it never does, the
  // attempt is considered ended after the settle time, unless a later cancellation replaced it.
  NSNumber *generation = @(++_lastGATTCancellationGeneration);
  _cancellingGATTGenerations[identifier] = generation;
  __weak __typeof__(self) weakSelf = self;
  dispatch_after(
      dispatch_time(DISPATCH_TIME_NOW, (int64_t)(_gattCancellationSettleTimeout * NSEC_PER_SEC)),
      _queue, ^{
        __strong __typeof__(self) strongSelf = weakSelf;
        if (!strongSelf ||
            ![strongSelf->_cancellingGATTGenerations[identifier] isEqualToNumber:generation]) {
          return;
        }
        GNCLoggerInfo(@"Cancelled GATT connection to peripheral %@ reported no end in time.",
                      identifier);
        [strongSelf finishGATTCancellationWithIdentifier:identifier];
      });

  GNCLoggerInfo(@"Cancelling GATT connection to peripheral %@ (pending: %@).", identifier,
                handler ? @"YES" : @"NO");
  [_centralManager cancelPeripheralConnection:peripheral];

  if (handler) {
    handler(nil, GATTConnectionCancelledError());
  }
}

// Completes the connection request deferred for @c identifier, if any, with a cancellation error.
// Its disconnection handler is dropped: it never connected.
- (void)cancelDeferredGATTConnectionWithIdentifier:(NSUUID *)identifier {
  dispatch_assert_queue(_queue);
  GNCDeferredGATTConnection *deferred = _deferredGATTConnections[identifier];
  if (!deferred) {
    return;
  }
  [_deferredGATTConnections removeObjectForKey:identifier];
  if (deferred.completionHandler) {
    deferred.completionHandler(nil, GATTConnectionCancelledError());
  }
}

// Ends the cancelled attempt to the peripheral with @c identifier, if one is waiting to end, and
// starts the connection request deferred behind it.
- (void)finishGATTCancellationWithIdentifier:(NSUUID *)identifier {
  dispatch_assert_queue(_queue);
  if (!_cancellingGATTGenerations[identifier]) {
    return;
  }
  [_cancellingGATTGenerations removeObjectForKey:identifier];

  GNCDeferredGATTConnection *deferred = _deferredGATTConnections[identifier];
  if (!deferred) {
    return;
  }
  [_deferredGATTConnections removeObjectForKey:identifier];
  [self internalConnectToGATTServerForPeripheral:deferred.peripheral
                            disconnectionHandler:deferred.disconnectionHandler
                               completionHandler:deferred.completionHandler];
}

- (void)internalOpenL2CAPChannel:(id<GNCPeripheral>)remotePeripheral {
  dispatch_assert_queue(_queue);

  __weak __typeof__(self) weakSelf = self;
  GNCOpenL2CAPStreamCompletionHandler handler =
      _l2capStreamCompletionHandlers[remotePeripheral.identifier];
  _l2capStreamCompletionHandlers[remotePeripheral.identifier] = nil;

  if (!handler) {
    return;
  }

  [_l2capClient
      openL2CAPChannelWithPSM:_l2capPSM
                   peripheral:remotePeripheral
            completionHandler:^(GNCBLEL2CAPStream *_Nullable stream, NSError *_Nullable error) {
              __typeof__(self) strongSelf = weakSelf;
              if (!strongSelf) {
                return;
              }
              dispatch_async(strongSelf->_queue, ^{
                if (error) {
                  handler(nil, error);
                } else {
                  handler(stream, nil);
                }
              });
            }];
}

#pragma mark - GNCCentralManagerDelegate

- (void)gnc_centralManagerDidUpdateState:(id<GNCCentralManager>)central {
  if (!_queue) {
    return;
  }
  dispatch_assert_queue(_queue);
  [self updateScanningState];
}

- (void)gnc_centralManager:(id<GNCCentralManager>)central
     didDiscoverPeripheral:(id<GNCPeripheral>)peripheral
         advertisementData:(NSDictionary<NSString *, id> *)advertisementData
                      RSSI:(NSNumber *)RSSI {
  dispatch_assert_queue(_queue);
  if (_advertisementFoundHandler) {
    _advertisementFoundHandler(peripheral, [self decodeAdvertisementData:advertisementData]);
  }
}

- (void)gnc_centralManager:(id<GNCCentralManager>)central
      didConnectPeripheral:(id<GNCPeripheral>)peripheral {
  dispatch_assert_queue(_queue);
  [self cancelConnectionTimeout];

  if (_l2capPSM > 0) {
    [self internalOpenL2CAPChannel:peripheral];
    return;
  }
  GNCGATTConnectionCompletionHandler handler =
      _gattConnectionCompletionHandlers[peripheral.identifier];
  _gattConnectionCompletionHandlers[peripheral.identifier] = nil;
  if (handler) {
    GNCBLEGATTClient *client =
        [[GNCBLEGATTClient alloc] initWithPeripheral:peripheral
                         requestDisconnectionHandler:^(id<GNCPeripheral> peripheral) {
                           dispatch_async(_queue, ^{
                             [_centralManager cancelPeripheralConnection:peripheral];
                           });
                         }];
    handler(client, nil);
  }
}

- (void)gnc_centralManager:(id<GNCCentralManager>)central
    didFailToConnectPeripheral:(id<GNCPeripheral>)peripheral
                         error:(nullable NSError *)error {
  dispatch_assert_queue(_queue);
  [self cancelConnectionTimeout];
  // A peripheral that failed to connect holds no link to release and reports no disconnection.
  [_gattPeripherals removeObjectForKey:peripheral.identifier];
  [_gattDisconnectionHandlers removeObjectForKey:peripheral.identifier];
  if (_l2capPSM > 0) {
    GNCOpenL2CAPStreamCompletionHandler l2capStreamCompletionhandler =
        _l2capStreamCompletionHandlers[peripheral.identifier];
    _l2capStreamCompletionHandlers[peripheral.identifier] = nil;
    if (l2capStreamCompletionhandler) {
      l2capStreamCompletionhandler(nil, error);
    }
  } else {
    GNCGATTConnectionCompletionHandler handler =
        _gattConnectionCompletionHandlers[peripheral.identifier];
    _gattConnectionCompletionHandlers[peripheral.identifier] = nil;
    if (handler) {
      handler(nil, error);
    }
  }
  // A cancelled attempt ends here. Requests made meanwhile were deferred, so nothing above was
  // theirs; the newest one starts now.
  [self finishGATTCancellationWithIdentifier:peripheral.identifier];
}

- (void)gnc_centralManager:(id<GNCCentralManager>)central
    didDisconnectPeripheral:(id<GNCPeripheral>)peripheral
                      error:(nullable NSError *)error {
  dispatch_assert_queue(_queue);
  [_gattPeripherals removeObjectForKey:peripheral.identifier];

  GNCGATTDisconnectionHandler handler = _gattDisconnectionHandlers[peripheral.identifier];
  _gattDisconnectionHandlers[peripheral.identifier] = nil;
  if (handler) {
    handler();
  }
  // A cancelled attempt ends here. Requests made meanwhile were deferred, so nothing above was
  // theirs; the newest one starts now.
  [self finishGATTCancellationWithIdentifier:peripheral.identifier];
}

#pragma mark - CBCentralManagerDelegate

- (void)centralManagerDidUpdateState:(CBCentralManager *)central {
  [self gnc_centralManagerDidUpdateState:central];
}

- (void)centralManager:(CBCentralManager *)central
    didDiscoverPeripheral:(CBPeripheral *)peripheral
        advertisementData:(NSDictionary<NSString *, id> *)advertisementData
                     RSSI:(NSNumber *)RSSI {
  [self gnc_centralManager:central
      didDiscoverPeripheral:peripheral
          advertisementData:advertisementData
                       RSSI:RSSI];
}

- (void)centralManager:(CBCentralManager *)central didConnectPeripheral:(CBPeripheral *)peripheral {
  [self gnc_centralManager:central didConnectPeripheral:peripheral];
}

- (void)centralManager:(CBCentralManager *)central
    didFailToConnectPeripheral:(CBPeripheral *)peripheral
                         error:(nullable NSError *)error {
  [self gnc_centralManager:central didFailToConnectPeripheral:peripheral error:error];
}

- (void)centralManager:(CBCentralManager *)central
    didDisconnectPeripheral:(CBPeripheral *)peripheral
                      error:(nullable NSError *)error {
  [self gnc_centralManager:central didDisconnectPeripheral:peripheral error:error];
}

@end

NS_ASSUME_NONNULL_END
