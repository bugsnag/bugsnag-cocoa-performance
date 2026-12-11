//
//  NetworkInternalRequestTests.mm
//  BugsnagPerformance-iOSTests
//
//  Copyright © 2026 Bugsnag. All rights reserved.
//

#import <XCTest/XCTest.h>
#import "Utils.h"
#import "../../Sources/BugsnagPerformance/Private/SpanAttributesProvider.h"
#import "../../Sources/BugsnagPerformance/Private/Instrumentation/NetworkInstrumentation/Lifecycle/NetworkLifecycleHandlerImpl.h"
#import "../../Sources/BugsnagPerformance/Private/Instrumentation/NetworkInstrumentation/Lifecycle/NetworkEarlyPhaseHandlerImpl.h"
#import "../../Sources/BugsnagPerformance/Private/Instrumentation/NetworkInstrumentation/State/NetworkInstrumentationStateRepositoryImpl.h"
#import "../../Sources/BugsnagPerformance/Private/Instrumentation/NetworkInstrumentation/System/NetworkInstrumentationSystemUtilsImpl.h"

using namespace bugsnag;

// The value bugsnag-cocoa sets on its own requests (BSGInternalRequestPropertyKey in BugsnagApiClient.m).
// Written out here so the test fails if the key in Utils.h drifts from the one bugsnag-cocoa uses.
static NSString * const BugsnagCocoaInternalRequestKey = @"com.bugsnag.internal-request";

namespace {
// Records how many network spans the lifecycle handler asked for. Returns nil spans, which the handler
// already tolerates (it only checks state.overallSpan before ending it).
class CountingNetworkSpanFactory: public NetworkSpanFactory {
public:
    int overallSpanCount{0};
    int otherSpanCount{0};

    BugsnagPerformanceSpan *startOverallNetworkSpan(NSString *, NSURL *, NSError *) noexcept {
        overallSpanCount++;
        return nil;
    }
    BugsnagPerformanceSpan *startInternalErrorSpan(NSString *, NSError *) noexcept {
        otherSpanCount++;
        return nil;
    }
    BugsnagPerformanceSpan *startNetworkSpan(NSString *, const SpanOptions &, NSDictionary *) noexcept {
        otherSpanCount++;
        return nil;
    }
    BugsnagPerformanceSpan *startNetworkSpan(NSString *, const SpanOptions &, BSGTriState, NSDictionary *) noexcept {
        otherSpanCount++;
        return nil;
    }
};
}

@interface NetworkInternalRequestTests : XCTestCase
@end

@implementation NetworkInternalRequestTests {
    NSURLSession *_session;
    std::shared_ptr<CountingNetworkSpanFactory> _spanFactory;
    std::shared_ptr<NetworkInstrumentationStateRepositoryImpl> _repository;
    std::shared_ptr<NetworkLifecycleHandlerImpl> _handler;
}

- (void)setUp {
    _session = [NSURLSession sessionWithConfiguration:[NSURLSessionConfiguration ephemeralSessionConfiguration]];
    auto spanAttributesProvider = std::make_shared<SpanAttributesProvider>();
    _spanFactory = std::make_shared<CountingNetworkSpanFactory>();
    _repository = std::make_shared<NetworkInstrumentationStateRepositoryImpl>();
    // No trace propagation URLs are configured, so the injector never touches its (null) collaborators.
    auto headerInjector = std::make_shared<NetworkHeaderInjector>(spanAttributesProvider, nullptr, nullptr);
    _handler = std::make_shared<NetworkLifecycleHandlerImpl>(spanAttributesProvider,
                                                             _spanFactory,
                                                             std::make_shared<NetworkEarlyPhaseHandlerImpl>(spanAttributesProvider),
                                                             std::make_shared<NetworkInstrumentationSystemUtilsImpl>(),
                                                             _repository,
                                                             headerInjector);
}

- (void)tearDown {
    [_session invalidateAndCancel];
}

// Created but never resumed, so nothing is sent.
- (NSURLSessionDataTask *)taskForRequest:(NSURLRequest *)request {
    return [_session dataTaskWithRequest:request];
}

- (NSMutableURLRequest *)requestWithURL:(NSString *)url internal:(BOOL)internal {
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:(NSURL *_Nonnull)[NSURL URLWithString:url]];
    if (internal) {
        [NSURLProtocol setProperty:@YES forKey:BugsnagCocoaInternalRequestKey inRequest:request];
    }
    return request;
}

#pragma mark BSGIsBugsnagInternalRequest

- (void)testKeyMatchesBugsnagCocoa {
    XCTAssertEqualObjects(BSGInternalRequestPropertyKey, BugsnagCocoaInternalRequestKey);
}

- (void)testMarkedRequestIsInternal {
    XCTAssertTrue(BSGIsBugsnagInternalRequest([self requestWithURL:@"https://notify.bugsnag.com" internal:YES]));
}

- (void)testUnmarkedRequestIsNotInternal {
    XCTAssertFalse(BSGIsBugsnagInternalRequest([self requestWithURL:@"https://notify.bugsnag.com" internal:NO]));
}

- (void)testNilRequestIsNotInternal {
    XCTAssertFalse(BSGIsBugsnagInternalRequest(nil));
}

- (void)testMarkerSurvivesCopyIntoTask {
    // The marker is set on the mutable request before the task is created. The task keeps its own copy,
    // and that copy is what the instrumentation reads.
    NSURLSessionDataTask *task = [self taskForRequest:[self requestWithURL:@"https://notify.bugsnag.com" internal:YES]];
    XCTAssertTrue(BSGIsBugsnagInternalRequest(task.originalRequest));
    XCTAssertTrue(BSGIsBugsnagInternalRequest(task.currentRequest));
}

#pragma mark NetworkLifecycleHandlerImpl

- (void)testInternalRequestIsNotTraced {
    NSURLSessionDataTask *task = [self taskForRequest:[self requestWithURL:@"https://sessions.bugsnag.com" internal:YES]];

    _handler->onTaskResume(task);

    XCTAssertNil(_repository->getInstrumentationState(task));
    XCTAssertEqual(_spanFactory->overallSpanCount, 0);
    XCTAssertEqual(_spanFactory->otherSpanCount, 0);
}

- (void)testInternalRequestToCustomEndpointIsNotTraced {
    // On-Premise: the marker is checked, not the host, so a custom server address is skipped too.
    NSURLSessionDataTask *task = [self taskForRequest:[self requestWithURL:@"https://bugsnag.example.com/config" internal:YES]];

    _handler->onTaskResume(task);

    XCTAssertNil(_repository->getInstrumentationState(task));
    XCTAssertEqual(_spanFactory->overallSpanCount, 0);
}

- (void)testAppRequestToBugsnagHostIsStillTraced {
    // Without the marker the request is the app's own, even if it goes to a Bugsnag host.
    NSURLSessionDataTask *task = [self taskForRequest:[self requestWithURL:@"https://notify.bugsnag.com" internal:NO]];

    _handler->onTaskResume(task);

    XCTAssertNotNil(_repository->getInstrumentationState(task));
    XCTAssertEqual(_spanFactory->overallSpanCount, 1);
}

- (void)testAppRequestIsTraced {
    NSURLSessionDataTask *task = [self taskForRequest:[self requestWithURL:@"https://example.com/products" internal:NO]];

    _handler->onTaskResume(task);

    XCTAssertNotNil(_repository->getInstrumentationState(task));
    XCTAssertEqual(_spanFactory->overallSpanCount, 1);
}

@end
