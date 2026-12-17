//
//  TCPLatencyTester.m
//  Scrcpy Remote
//
//  Created by Claude on 12/27/24.
//

#import "TCPLatencyTester.h"
#import <arpa/inet.h>
#import <sys/socket.h>
#import <netinet/in.h>
#import <netdb.h>
#import <errno.h>
#import <fcntl.h>
#import <poll.h>
#import <unistd.h>
#import <string.h>

// Debug logging macro - displays both to console and printf for CLI use
#define LOG_DEBUG(fmt, ...) do { \
    NSLog(@"[TCPLatencyTester] " fmt, ##__VA_ARGS__); \
    printf("[TCPLatencyTester] " fmt "\n", ##__VA_ARGS__); \
} while(0)

// Standard MS-RDPBCGR 2.2.1.1 Client X.224 Connection Request PDU (19 bytes):
// TPKT v3 (len 19) + X.224 CR TPDU + RDP_NEG_REQ (PROTOCOL_SSL | PROTOCOL_HYBRID)
static const uint8_t kRDPX224ConnectionRequest[19] = {
    0x03, 0x00, 0x00, 0x13,
    0x0e, 0xe0, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x01, 0x00, 0x08, 0x00, 0x03, 0x00, 0x00, 0x00
};

@interface TCPLatencyTester ()

@property (nonatomic, readwrite, copy) NSString *host;
@property (nonatomic, readwrite, copy) NSString *port;

@end

@implementation TCPLatencyTester

#pragma mark - Initialization

- (instancetype)initWithHost:(NSString *)host port:(NSString *)port {
    self = [super init];
    if (self) {
        _host = [host copy];
        _port = [port copy];
        _connectionTimeout = 3.0; // Bounded 3s connect timeout (prevents 75s iOS blocking SYN hang)
        _readTimeout = 3.0;       // Bounded 3s read timeout
        _probeMode = TCPLatencyProbeModeAuto;

        LOG_DEBUG("Initialized with target: %s:%s", [_host UTF8String], [_port UTF8String]);
    }
    return self;
}

- (instancetype)initWithHost:(NSString *)host portNumber:(NSInteger)port {
    return [self initWithHost:host port:[NSString stringWithFormat:@"%ld", (long)port]];
}

#pragma mark - Public Methods

- (void)testLatency:(TCPLatencyCallback)completion {
    [self testLatencyWithCustomData:nil completion:completion];
}

- (void)testLatencyWithCustomData:(NSData *)data completion:(TCPLatencyCallback)completion {
    LOG_DEBUG("Starting TCP latency test to %s:%s (probeMode=%ld)",
              [self.host UTF8String], [self.port UTF8String], (long)self.probeMode);

    if (!self.host || self.host.length == 0) {
        NSError *error = [NSError errorWithDomain:@"TCPLatencyTester"
                                             code:1001
                                         userInfo:@{NSLocalizedDescriptionKey: @"Invalid host"}];
        LOG_DEBUG("Error: Invalid host");
        completion(nil, error);
        return;
    }

    if (!self.port || self.port.length == 0) {
        NSError *error = [NSError errorWithDomain:@"TCPLatencyTester"
                                             code:1002
                                         userInfo:@{NSLocalizedDescriptionKey: @"Invalid port"}];
        LOG_DEBUG("Error: Invalid port");
        completion(nil, error);
        return;
    }

    // Run asynchronously on concurrent queue so multiple devices can test independently
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0), ^{
        [self performTCPLatencyTestWithCustomData:data completion:completion];
    });
}

- (void)testAverageLatencyWithCount:(NSInteger)count completion:(TCPLatencyCallback)completion {
    if (count <= 0) {
        count = 1;
    }

    LOG_DEBUG("Starting average TCP latency test with %ld iterations", (long)count);

    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSMutableArray<NSNumber *> *results = [NSMutableArray array];
        NSError *lastError = nil;

        for (NSInteger i = 0; i < count; i++) {
            LOG_DEBUG("Running TCP latency test iteration %ld of %ld", (long)(i + 1), (long)count);

            dispatch_semaphore_t semaphore = dispatch_semaphore_create(0);
            __block NSNumber *testResult = nil;
            __block NSError *testError = nil;

            [self testLatency:^(NSNumber * _Nullable latencyMs, NSError * _Nullable error) {
                testResult = latencyMs;
                testError = error;
                dispatch_semaphore_signal(semaphore);
            }];

            // Bounded wait (safety margin over connect + read timeout) so semaphore can never deadlock
            NSTimeInterval maxWait = MAX(2.0, self.connectionTimeout + self.readTimeout + 2.0);
            dispatch_time_t waitTime = dispatch_time(DISPATCH_TIME_NOW, (int64_t)(maxWait * NSEC_PER_SEC));
            if (dispatch_semaphore_wait(semaphore, waitTime) != 0) {
                testError = [NSError errorWithDomain:@"TCPLatencyTester"
                                                code:1005
                                            userInfo:@{NSLocalizedDescriptionKey: @"Latency test timed out"}];
            }

            if (testResult && !testError) {
                [results addObject:testResult];
                LOG_DEBUG("Test iteration %ld succeeded: %.2f ms", (long)(i + 1), [testResult doubleValue]);
            } else {
                lastError = testError;
                LOG_DEBUG("Test iteration %ld failed: %s", (long)(i + 1),
                          testError ? [testError.localizedDescription UTF8String] : "unknown error");
            }

            if (i < count - 1) {
                usleep(100000);
            }
        }

        if (results.count > 0) {
            double total = 0.0;
            for (NSNumber *result in results) {
                total += [result doubleValue];
            }
            double average = total / results.count;
            LOG_DEBUG("Average TCP latency across %lu/%ld successful tests: %.2f ms",
                      (unsigned long)results.count, (long)count, average);
            completion(@(average), nil);
        } else {
            NSError *noResultsError = lastError ?: [NSError errorWithDomain:@"TCPLatencyTester"
                                                                       code:1004
                                                                   userInfo:@{NSLocalizedDescriptionKey: @"No successful TCP latency tests"}];
            LOG_DEBUG("Error: No successful TCP latency tests");
            completion(nil, noResultsError);
        }
    });
}

#pragma mark - Non-Blocking Socket Helpers

- (TCPLatencyProbeMode)effectiveProbeMode {
    if (self.probeMode != TCPLatencyProbeModeAuto) {
        return self.probeMode;
    }
    NSInteger portNum = [self.port integerValue];
    if (portNum == 22) {
        return TCPLatencyProbeModeSSH;
    }
    if (portNum == 3389) {
        return TCPLatencyProbeModeRDP;
    }
    if (portNum >= 5900 && portNum <= 5999) {
        return TCPLatencyProbeModeVNC;
    }
    return TCPLatencyProbeModeTCPConnect;
}

/// Connects to host:port using thread-safe getaddrinfo + non-blocking connect() + poll()
/// so unreachable LAN hosts fail strictly within timeoutSeconds instead of hanging ~75s.
- (int)connectNonBlockingWithTimeout:(NSTimeInterval)timeoutSeconds error:(NSError **)outError {
    struct addrinfo hints;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    hints.ai_protocol = IPPROTO_TCP;

    struct addrinfo *res = NULL;
    int gaiErr = getaddrinfo(self.host.UTF8String, self.port.UTF8String, &hints, &res);
    if (gaiErr != 0 || res == NULL) {
        if (outError) {
            NSString *msg = [NSString stringWithFormat:@"Failed to resolve host %@: %s",
                             self.host, gai_strerror(gaiErr)];
            *outError = [NSError errorWithDomain:@"TCPLatencyTester"
                                            code:2003
                                        userInfo:@{NSLocalizedDescriptionKey: msg}];
        }
        return -1;
    }

    int connectedFd = -1;
    int lastErrno = ETIMEDOUT;
    CFAbsoluteTime deadline = CFAbsoluteTimeGetCurrent() + MAX(0.5, timeoutSeconds);

    for (struct addrinfo *rp = res; rp != NULL; rp = rp->ai_next) {
        NSTimeInterval remaining = deadline - CFAbsoluteTimeGetCurrent();
        if (remaining <= 0) {
            lastErrno = ETIMEDOUT;
            break;
        }

        int fd = socket(rp->ai_family, rp->ai_socktype, rp->ai_protocol);
        if (fd < 0) {
            lastErrno = errno;
            continue;
        }

#ifdef SO_NOSIGPIPE
        int noSigPipe = 1;
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, sizeof(noSigPipe));
#endif

        int flags = fcntl(fd, F_GETFL, 0);
        if (flags < 0 || fcntl(fd, F_SETFL, flags | O_NONBLOCK) < 0) {
            lastErrno = errno;
            close(fd);
            continue;
        }

        int rc = connect(fd, rp->ai_addr, rp->ai_addrlen);
        if (rc == 0) {
            connectedFd = fd;
            break;
        }

        if (errno != EINPROGRESS) {
            lastErrno = errno;
            close(fd);
            continue;
        }

        // Wait for non-blocking connect completion with poll() up to remaining deadline
        while (YES) {
            NSTimeInterval rem = deadline - CFAbsoluteTimeGetCurrent();
            if (rem <= 0) {
                lastErrno = ETIMEDOUT;
                close(fd);
                fd = -1;
                break;
            }
            int timeoutMs = (int)MAX(1.0, rem * 1000.0);
            struct pollfd pfd;
            pfd.fd = fd;
            pfd.events = POLLOUT;
            pfd.revents = 0;

            int prc = poll(&pfd, 1, timeoutMs);
            if (prc < 0) {
                if (errno == EINTR) {
                    continue;
                }
                lastErrno = errno;
                close(fd);
                fd = -1;
                break;
            } else if (prc == 0) {
                lastErrno = ETIMEDOUT;
                close(fd);
                fd = -1;
                break;
            }

            int soErr = 0;
            socklen_t soLen = sizeof(soErr);
            if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &soLen) < 0) {
                lastErrno = errno;
                close(fd);
                fd = -1;
                break;
            }
            if (soErr != 0) {
                lastErrno = soErr;
                close(fd);
                fd = -1;
                break;
            }

            connectedFd = fd;
            break;
        }

        if (connectedFd >= 0) {
            break;
        }
    }

    freeaddrinfo(res);

    if (connectedFd < 0 && outError) {
        NSString *msg = (lastErrno == ETIMEDOUT)
            ? [NSString stringWithFormat:@"Connection timed out to %@:%@", self.host, self.port]
            : [NSString stringWithFormat:@"Failed to connect to %@:%@ (%s)", self.host, self.port, strerror(lastErrno)];
        *outError = [NSError errorWithDomain:@"TCPLatencyTester"
                                        code:2004
                                    userInfo:@{NSLocalizedDescriptionKey: msg}];
    }
    return connectedFd;
}

- (BOOL)sendAllBytes:(const uint8_t *)bytes
              length:(size_t)length
            onSocket:(int)fd
            deadline:(CFAbsoluteTime)deadline
               error:(NSError **)outError {
    size_t sentTotal = 0;
    while (sentTotal < length) {
        NSTimeInterval rem = deadline - CFAbsoluteTimeGetCurrent();
        if (rem <= 0) {
            if (outError) {
                *outError = [NSError errorWithDomain:@"TCPLatencyTester"
                                                code:2005
                                            userInfo:@{NSLocalizedDescriptionKey: @"Send timed out"}];
            }
            return NO;
        }

        struct pollfd pfd = { .fd = fd, .events = POLLOUT, .revents = 0 };
        int prc = poll(&pfd, 1, (int)MAX(1.0, rem * 1000.0));
        if (prc < 0) {
            if (errno == EINTR) continue;
            if (outError) {
                *outError = [NSError errorWithDomain:@"TCPLatencyTester"
                                                code:2005
                                            userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"Send poll failed: %s", strerror(errno)]}];
            }
            return NO;
        }
        if (prc == 0) {
            if (outError) {
                *outError = [NSError errorWithDomain:@"TCPLatencyTester"
                                                code:2005
                                            userInfo:@{NSLocalizedDescriptionKey: @"Send timed out"}];
            }
            return NO;
        }

        ssize_t n = send(fd, bytes + sentTotal, length - sentTotal, 0);
        if (n < 0) {
            if (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) continue;
            if (outError) {
                *outError = [NSError errorWithDomain:@"TCPLatencyTester"
                                                code:2005
                                            userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"Failed to send probe: %s", strerror(errno)]}];
            }
            return NO;
        }
        if (n == 0) {
            if (outError) {
                *outError = [NSError errorWithDomain:@"TCPLatencyTester"
                                                code:2005
                                            userInfo:@{NSLocalizedDescriptionKey: @"Connection closed while sending probe"}];
            }
            return NO;
        }
        sentTotal += (size_t)n;
    }
    return YES;
}

- (ssize_t)recvAnyBytes:(uint8_t *)buffer
              maxLength:(size_t)maxLength
               onSocket:(int)fd
               deadline:(CFAbsoluteTime)deadline
                  error:(NSError **)outError {
    while (YES) {
        NSTimeInterval rem = deadline - CFAbsoluteTimeGetCurrent();
        if (rem <= 0) {
            if (outError) {
                *outError = [NSError errorWithDomain:@"TCPLatencyTester"
                                                code:2006
                                            userInfo:@{NSLocalizedDescriptionKey: @"Receive timed out"}];
            }
            return -1;
        }

        struct pollfd pfd = { .fd = fd, .events = POLLIN, .revents = 0 };
        int prc = poll(&pfd, 1, (int)MAX(1.0, rem * 1000.0));
        if (prc < 0) {
            if (errno == EINTR) continue;
            if (outError) {
                *outError = [NSError errorWithDomain:@"TCPLatencyTester"
                                                code:2006
                                            userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"Receive poll failed: %s", strerror(errno)]}];
            }
            return -1;
        }
        if (prc == 0) {
            if (outError) {
                *outError = [NSError errorWithDomain:@"TCPLatencyTester"
                                                code:2006
                                            userInfo:@{NSLocalizedDescriptionKey: @"Receive timed out"}];
            }
            return -1;
        }

        ssize_t n = recv(fd, buffer, maxLength, 0);
        if (n < 0) {
            if (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) continue;
            if (outError) {
                *outError = [NSError errorWithDomain:@"TCPLatencyTester"
                                                code:2006
                                            userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"Failed to receive response: %s", strerror(errno)]}];
            }
            return -1;
        }
        if (n == 0) {
            if (outError) {
                *outError = [NSError errorWithDomain:@"TCPLatencyTester"
                                                code:2006
                                            userInfo:@{NSLocalizedDescriptionKey: @"Remote closed connection without response"}];
            }
            return 0;
        }
        return n;
    }
}

#pragma mark - Private Implementation

- (void)performTCPLatencyTestWithCustomData:(NSData * _Nullable)customData completion:(TCPLatencyCallback)completion {
    int socketFd = -1;
    NSError *error = nil;
    NSNumber *latencyMs = nil;

    @try {
        CFAbsoluteTime startTime = CFAbsoluteTimeGetCurrent();

        socketFd = [self connectNonBlockingWithTimeout:self.connectionTimeout error:&error];
        if (socketFd < 0) {
            LOG_DEBUG("Error: %s", [error.localizedDescription UTF8String]);
            return;
        }

        CFAbsoluteTime afterConnect = CFAbsoluteTimeGetCurrent();
        double connectMs = (afterConnect - startTime) * 1000.0;
        LOG_DEBUG("Connected to %s:%s in %.2f ms", [self.host UTF8String], [self.port UTF8String], connectMs);

        CFAbsoluteTime ioDeadline = afterConnect + MAX(0.5, self.readTimeout);
        uint8_t buffer[1024];

        if (customData && customData.length > 0) {
            if (![self sendAllBytes:(const uint8_t *)customData.bytes
                             length:customData.length
                           onSocket:socketFd
                           deadline:ioDeadline
                              error:&error]) {
                return;
            }
            ssize_t n = [self recvAnyBytes:buffer maxLength:sizeof(buffer) onSocket:socketFd deadline:ioDeadline error:&error];
            if (n <= 0) {
                return;
            }
            double totalMs = (CFAbsoluteTimeGetCurrent() - startTime) * 1000.0;
            latencyMs = @(MAX(1.0, totalMs));
            return;
        }

        TCPLatencyProbeMode mode = [self effectiveProbeMode];
        switch (mode) {
            case TCPLatencyProbeModeTCPConnect: {
                latencyMs = @(MAX(1.0, connectMs));
                break;
            }
            case TCPLatencyProbeModeVNC: {
                // VNC servers immediately send their "RFB xxx.yyy\n" ProtocolVersion banner upon connect.
                // Waiting for the banner measures real end-to-end RTT even through Tailscale 127.0.0.1 forwards.
                ssize_t n = [self recvAnyBytes:buffer maxLength:sizeof(buffer) onSocket:socketFd deadline:ioDeadline error:&error];
                if (n <= 0) {
                    return;
                }
                double totalMs = (CFAbsoluteTimeGetCurrent() - startTime) * 1000.0;
                LOG_DEBUG("VNC probe succeeded (%zd bytes) in %.2f ms", n, totalMs);
                latencyMs = @(MAX(1.0, totalMs));
                break;
            }
            case TCPLatencyProbeModeRDP: {
                // Send standard ISO X.224 Connection Request TPKT PDU (Windows RDP / xrdp rejects plain "PING\n")
                if (![self sendAllBytes:kRDPX224ConnectionRequest
                                 length:sizeof(kRDPX224ConnectionRequest)
                               onSocket:socketFd
                               deadline:ioDeadline
                                  error:&error]) {
                    return;
                }
                ssize_t n = [self recvAnyBytes:buffer maxLength:sizeof(buffer) onSocket:socketFd deadline:ioDeadline error:&error];
                if (n <= 0) {
                    return;
                }
                double totalMs = (CFAbsoluteTimeGetCurrent() - startTime) * 1000.0;
                LOG_DEBUG("RDP X.224 probe succeeded (%zd bytes, first=0x%02x) in %.2f ms", n, buffer[0], totalMs);
                latencyMs = @(MAX(1.0, totalMs));
                break;
            }
            case TCPLatencyProbeModeSSH: {
                // RFC 4253: SSH servers immediately send their "SSH-2.0-..." identification banner upon connect.
                // Waiting for the banner measures real end-to-end RTT for both LAN and Tailscale 127.0.0.1 forwards.
                ssize_t n = [self recvAnyBytes:buffer maxLength:sizeof(buffer) onSocket:socketFd deadline:ioDeadline error:&error];
                if (n <= 0) {
                    return;
                }
                double totalMs = (CFAbsoluteTimeGetCurrent() - startTime) * 1000.0;
                LOG_DEBUG("SSH banner probe succeeded (%zd bytes) in %.2f ms", n, totalMs);
                latencyMs = @(MAX(1.0, totalMs));
                break;
            }
            case TCPLatencyProbeModeAuto: {
                latencyMs = @(MAX(1.0, connectMs));
                break;
            }
        }
    }
    @catch (NSException *exception) {
        LOG_DEBUG("Exception occurred: %s", [exception.reason UTF8String]);
        error = [NSError errorWithDomain:@"TCPLatencyTester"
                                    code:2010
                                userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"Exception: %@", exception.reason]}];
    }
    @finally {
        if (socketFd >= 0) {
            close(socketFd);
        }

        if (latencyMs) {
            LOG_DEBUG("TCP test completed with latency: %.2f ms", [latencyMs doubleValue]);
            completion(latencyMs, nil);
        } else if (error) {
            LOG_DEBUG("TCP test failed with error: %s", [error.localizedDescription UTF8String]);
            completion(nil, error);
        } else {
            NSError *genericError = [NSError errorWithDomain:@"TCPLatencyTester"
                                                        code:2099
                                                    userInfo:@{NSLocalizedDescriptionKey: @"No TCP latency results"}];
            completion(nil, genericError);
        }
    }
}

@end
