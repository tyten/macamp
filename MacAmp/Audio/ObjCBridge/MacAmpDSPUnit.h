#import <AVFoundation/AVFoundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Ring layout shared with DSP/Effect plug-ins (`audio.process`, plugins/SDK.md). Offsets in bytes.
enum {
    MacAmpDSPRingMagic = 0x5244414D, // "MADR" read as little-endian bytes
    MacAmpDSPRingVersion = 1,
    MacAmpDSPRingWrittenOffset = 64,
    MacAmpDSPRingProcessedOffset = 128,
    MacAmpDSPRingDataOffset = 4096,
};

/// Ring a plug-in writes the sound of its own playlist entry into (`audio.source`, plugins/SDK.md). Offsets in bytes;
/// the header fields up to `frames` and the data offset are the DSP ring's.
enum {
    MacAmpSourceRingMagic = 0x5253414D, // "MASR" read as little-endian bytes
    MacAmpSourceRingVersion = 1,
    MacAmpSourceRingWrittenOffset = 64,
    MacAmpSourceRingReadOffset = 128,
    MacAmpSourceRingEndedOffset = 192,
};

/// Counters shared with a plug-in process: Swift has no C11 atomics before macOS 15
static inline uint64_t MacAmpRingLoad(const uint64_t *counter) { return __atomic_load_n(counter, __ATOMIC_ACQUIRE); }
static inline void MacAmpRingStore(uint64_t *counter, uint64_t value) { __atomic_store_n(counter, value, __ATOMIC_RELEASE); }

/// A DSP/Effect plug-in in the engine's chain. Every block goes into the ring's `in` half; what comes out is the
/// plug-in's `out` half `latency` frames later, or the same frames unprocessed when the plug-in hasn't done them in
/// time (slow, crashed, not started): the sound never stops or shifts. The render path takes no locks and allocates
/// nothing; the plug-in process is never waited for.
@interface MacAmpDSPUnit : AUAudioUnit

@property (class, readonly) AudioComponentDescription componentDescription;
/// Once, before `AVAudioUnit instantiateWithComponentDescription:`
+ (void)registerUnit;

/// Where ring files are made (the plug-in's cache folder); none: the unit passes sound through
@property (nonatomic, copy, nullable) NSURL *ringFolder;
/// Frames in each half of the ring and the delay the plug-in gets
@property (nonatomic) uint32_t ringFrames;
@property (nonatomic) double latencySeconds;
/// Called when render resources are allocated with a new ring (the format may have changed): path, rate, channels,
/// frames, latency. On the thread that started the engine.
@property (nonatomic, copy, nullable) void (^ringReady)(NSString *path, double rate, uint32_t channels, uint32_t frames, uint32_t latency);

/// Frames before this moment are dropped from the output (a seek): `latency` of silence instead of the old position
- (void)flush;

/// For tests and the log: frames sent processed / unprocessed since the ring was made
@property (nonatomic, readonly) uint64_t wetFrames;
@property (nonatomic, readonly) uint64_t dryFrames;

@end

NS_ASSUME_NONNULL_END
