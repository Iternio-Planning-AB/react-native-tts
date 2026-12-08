//
//  TextToSpeech.m
//  TextToSpeech
//
//  Created by Anton Krasovsky on 27/09/2016.
//  Copyright © 2016 Anton Krasovsky. All rights reserved.
//

#import <React/RCTBridge.h>
#import <React/RCTEventDispatcher.h>
#import <React/RCTLog.h>
#import <os/log.h>
#import <QuartzCore/QuartzCore.h>

#import "TextToSpeech.h"

// Singleton instance for New Architecture compatibility
static TextToSpeech *_sharedInstance = nil;

// How long after the last utterance the session is deactivated: lets the synthesizer's audio
// drain, and keeps the other audio ducked between back-to-back utterances. Retries back off by
// this step, as deactivating fails while audio still runs.
static const NSTimeInterval kDeactivateDelay = 0.2;
static const NSUInteger kDeactivateAttempts = 5;
// After that, keep retrying at this pace rather than giving up, which would leave the other
// audio ducked until the next utterance
static const NSTimeInterval kDeactivateSlowRetry = 2.0;

// os_log rather than RCTLog, which drops warnings in release builds. Read with Console.app or
// `log stream --predicate 'subsystem == "net.no_mad.tts"'`.
static os_log_t TtsLog(void)
{
    static os_log_t log;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        log = os_log_create("net.no_mad.tts", "audiosession");
    });
    return log;
}

@implementation TextToSpeech {
    NSString * _ignoreSilentSwitch;
    // Activation and deactivation run here, one after the other, in the order the synthesizer
    // reported start and end. On a concurrent queue a quick start/end pair could run end first,
    // leaving the session active and the other audio ducked with nothing speaking.
    dispatch_queue_t _audioSessionQueue;
    // Only touched on _audioSessionQueue
    NSMutableSet<NSNumber *> *_speakingUtterances;
    BOOL _owesDeactivation;
    NSUInteger _sessionGeneration;
    // Rendered (never played) by the synthesizer once a default voice is set, so its first real
    // utterance doesn't wait seconds for the voice. Its delegate callbacks are ignored.
    AVSpeechUtterance *_warmUpUtterance;
    NSString *_warmedUpVoiceId;
}

@synthesize bridge = _bridge;

RCT_EXPORT_MODULE()

+ (instancetype)sharedInstance
{
    return _sharedInstance;
}

-(NSArray<NSString *> *)supportedEvents
{
    return @[@"tts-start", @"tts-finish", @"tts-pause", @"tts-resume", @"tts-progress", @"tts-cancel"];
}

-(instancetype)init
{
    // If we already have a shared instance, return it instead of creating a new one
    // This ensures singleton behavior in React Native New Architecture
    if (_sharedInstance != nil) {
        return _sharedInstance;
    }
    
    self = [super init];
    if (self) {
        _synthesizer = [AVSpeechSynthesizer new];
        _synthesizer.delegate = self;
        _ducking = false;
        _ignoreSilentSwitch = @"inherit"; // inherit, ignore, obey
        _audioSessionQueue = dispatch_queue_create("net.no_mad.tts.audiosession", DISPATCH_QUEUE_SERIAL);
        _speakingUtterances = [NSMutableSet new];
        _owesDeactivation = NO;
        _sessionGeneration = 0;
        _sharedInstance = self;
        [self observeRouteLoss];
    }

    return self;
}

// When the output goes away mid-utterance (CarPlay or headphones disconnected), the synthesizer
// stalls without a callback and speaks the rest once audio returns, seconds later. Drop the
// utterance instead: a late navigation instruction is wrong, and stopping reports didCancel.
-(void)observeRouteLoss
{
    [[NSNotificationCenter defaultCenter] addObserverForName:AVAudioSessionRouteChangeNotification
                                                      object:nil
                                                       queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(NSNotification *note) {
        NSUInteger reason = [note.userInfo[AVAudioSessionRouteChangeReasonKey] unsignedIntegerValue];
        if (reason != AVAudioSessionRouteChangeReasonOldDeviceUnavailable) {
            return;
        }
        if (!self.synthesizer.isSpeaking && !self.synthesizer.isPaused) {
            return;
        }
        BOOL stopped = [self.synthesizer stopSpeakingAtBoundary:AVSpeechBoundaryImmediate];
        os_log(TtsLog(), "route lost while speaking: stopped=%d", stopped);
    }];
}

+ (bool)requiresMainQueueSetup
{
    return true;
}

RCT_EXPORT_METHOD(speak:(NSString *)text
                  params:(NSDictionary *)params
                  resolve:(RCTPromiseResolveBlock)resolve
                  reject:(RCTPromiseRejectBlock)reject)
{
    if(!text) {
        reject(@"no_text", @"No text to speak", nil);
        return;
    }

    AVSpeechUtterance *utterance = [[AVSpeechUtterance alloc] initWithString:text];

    NSString* voice = [params valueForKey:@"iosVoiceId"];
    if (voice) {
        utterance.voice = [AVSpeechSynthesisVoice voiceWithIdentifier:voice];
    } else if (_defaultVoice) {
        utterance.voice = _defaultVoice;
    }

    float rate = [[params valueForKey:@"rate"] floatValue];
    if (rate) {
        if(rate > AVSpeechUtteranceMinimumSpeechRate && rate < AVSpeechUtteranceMaximumSpeechRate) {
            utterance.rate = rate;
        } else {
            reject(@"bad_rate", @"Wrong rate value", nil);
            return;
        }
    } else if (_defaultRate) {
        utterance.rate = _defaultRate;
    }

    if (_defaultPitch) {
        utterance.pitchMultiplier = _defaultPitch;
    }

    if([_ignoreSilentSwitch isEqualToString:@"ignore"]) {
        // Build options based on ducking setting
        AVAudioSessionCategoryOptions options = AVAudioSessionCategoryOptionInterruptSpokenAudioAndMixWithOthers;
        if (_ducking) {
            options |= AVAudioSessionCategoryOptionDuckOthers;
        }
        
        [[AVAudioSession sharedInstance]
         setCategory:AVAudioSessionCategoryPlayback
         mode:AVAudioSessionModeVoicePrompt
         options:options
         error:nil
        ];
    } else if([_ignoreSilentSwitch isEqualToString:@"obey"]) {
        [[AVAudioSession sharedInstance] setCategory:AVAudioSessionCategoryAmbient error:nil];
    }

    [self.synthesizer speakUtterance:utterance];
    resolve([NSNumber numberWithUnsignedLong:utterance.hash]);
}

RCT_EXPORT_METHOD(stop:(BOOL)onWordBoundary resolve:(RCTPromiseResolveBlock)resolve reject:(__unused RCTPromiseRejectBlock)reject)
{
    AVSpeechBoundary boundary;

    if(onWordBoundary) {
        boundary = AVSpeechBoundaryWord;
    } else {
        boundary = AVSpeechBoundaryImmediate;
    }

    bool stopped = [self.synthesizer stopSpeakingAtBoundary:boundary];

    resolve([NSNumber numberWithBool:stopped]);
}

RCT_EXPORT_METHOD(pause:(BOOL)onWordBoundary resolve:(RCTPromiseResolveBlock)resolve reject:(__unused RCTPromiseRejectBlock)reject)
{
    AVSpeechBoundary boundary;

    if(onWordBoundary) {
        boundary = AVSpeechBoundaryWord;
    } else {
        boundary = AVSpeechBoundaryImmediate;
    }

    bool paused = [self.synthesizer pauseSpeakingAtBoundary:boundary];

    resolve([NSNumber numberWithBool:paused]);
}

RCT_EXPORT_METHOD(resume:(RCTPromiseResolveBlock)resolve reject:(__unused RCTPromiseRejectBlock)reject)
{
    bool continued = [self.synthesizer continueSpeaking];

    resolve([NSNumber numberWithBool:continued]);
}


RCT_EXPORT_METHOD(setDucking:(BOOL)ducking
                  resolve:(RCTPromiseResolveBlock)resolve
                  reject:(__unused RCTPromiseRejectBlock)reject)
{
    _ducking = (bool)ducking;

    if(ducking) {
        AVAudioSession *session = [AVAudioSession sharedInstance];
        [session setCategory:AVAudioSessionCategoryPlayback
                        mode:AVAudioSessionModeVoicePrompt
                     options:(AVAudioSessionCategoryOptionDuckOthers|AVAudioSessionCategoryOptionInterruptSpokenAudioAndMixWithOthers)
                       error:nil];
    }

    resolve(@"success");
}

RCT_EXPORT_METHOD(setDefaultLanguage:(NSString *)language
                  resolve:(RCTPromiseResolveBlock)resolve
                  reject:(RCTPromiseRejectBlock)reject)
{
    AVSpeechSynthesisVoice *voice = [AVSpeechSynthesisVoice voiceWithLanguage:language];

    if(voice) {
        _defaultVoice = voice;
        resolve(@"success");
    } else {
        reject(@"not_found", @"Language not found", nil);
    }
}

// Loads the voice by rendering a word to buffers, never to the speaker: no audio session change,
// so other audio isn't ducked. Premium voices otherwise take seconds before their first word.
// Has to run on the synthesizer that speaks: warming up another one doesn't help it.
-(void)warmUpVoice:(AVSpeechSynthesisVoice *)voice
{
    if (@available(iOS 13.0, *)) {
        if ([voice.identifier isEqualToString:_warmedUpVoiceId]) {
            return;
        }
        _warmedUpVoiceId = voice.identifier;

        AVSpeechUtterance *utterance = [[AVSpeechUtterance alloc] initWithString:@"ok"];
        utterance.voice = voice;
        _warmUpUtterance = utterance;
        CFTimeInterval started = CACurrentMediaTime();
        __block BOOL logged = NO;
        [self.synthesizer writeUtterance:utterance toBufferCallback:^(AVAudioBuffer *buffer) {
            if (!logged) {
                logged = YES;
                os_log(TtsLog(), "warm-up of %{public}@ took %.0f ms", voice.identifier,
                       (CACurrentMediaTime() - started) * 1000);
            }
        }];
    }
}

RCT_EXPORT_METHOD(setDefaultVoice:(NSString *)identifier
                  resolve:(RCTPromiseResolveBlock)resolve
                  reject:(RCTPromiseRejectBlock)reject)
{
    AVSpeechSynthesisVoice *voice = [AVSpeechSynthesisVoice voiceWithIdentifier:identifier];

    if(voice) {
        _defaultVoice = voice;
        [self warmUpVoice:voice];
        resolve(@"success");
    } else {
        reject(@"not_found", @"Voice not found", nil);
    }
}

RCT_EXPORT_METHOD(setDefaultRate:(float)rate
                  skipTransform:(bool *)skipTransform // not used, compatibility with Android native module signature
                  resolve:(RCTPromiseResolveBlock)resolve
                  reject:(RCTPromiseRejectBlock)reject)
{
    if(rate > AVSpeechUtteranceMinimumSpeechRate && rate < AVSpeechUtteranceMaximumSpeechRate) {
        _defaultRate = rate;
        resolve(@"success");
    } else {
        reject(@"bad_rate", @"Wrong rate value", nil);
    }
}

RCT_EXPORT_METHOD(setDefaultPitch:(float)pitch
                  resolve:(RCTPromiseResolveBlock)resolve
                  reject:(RCTPromiseRejectBlock)reject)
{
    if(pitch > 0.5 && pitch < 2.0) {
        _defaultPitch = pitch;
        resolve(@"success");
    } else {
        reject(@"bad_rate", @"Wrong pitch value", nil);
    }
}

RCT_EXPORT_METHOD(setIgnoreSilentSwitch:(NSString *)ignoreSilentSwitch
                  resolve:(RCTPromiseResolveBlock)resolve
                  reject:(RCTPromiseRejectBlock)reject)
{
    if(ignoreSilentSwitch) {
        _ignoreSilentSwitch = ignoreSilentSwitch;
        resolve(@"success");
    }
}

RCT_EXPORT_METHOD(getDefaultVoiceIdentifier:(NSString *)language
                  resolve:(RCTPromiseResolveBlock)resolve
                  reject:(RCTPromiseRejectBlock)reject)
{
    AVSpeechSynthesisVoice *voice = [AVSpeechSynthesisVoice voiceWithLanguage:language];

    if(voice) {
        resolve(voice.identifier);
    } else {
        reject(@"not_found", @"Language not found", nil);
    }
}

RCT_EXPORT_METHOD(voices:(RCTPromiseResolveBlock)resolve
                  reject:(__unused RCTPromiseRejectBlock)reject)
{
    NSMutableArray *voices = [NSMutableArray new];

    for (AVSpeechSynthesisVoice *voice in [AVSpeechSynthesisVoice speechVoices]) {
        if (@available(iOS 16.0, *)) {
            [voices addObject:@{
                @"id": voice.identifier,
                @"name": voice.name,
                @"language": voice.language,
                @"quality": (voice.quality == AVSpeechSynthesisVoiceQualityEnhanced) ? @500 : (voice.quality == AVSpeechSynthesisVoiceQualityPremium) ? @800 : @300
            }];
        } else {
            [voices addObject:@{
                @"id": voice.identifier,
                @"name": voice.name,
                @"language": voice.language,
                @"quality": (voice.quality == AVSpeechSynthesisVoiceQualityEnhanced) ? @500 : @300
            }];
        }
    }

    resolve(voices);
}

// Runs on _audioSessionQueue
-(void)scheduleDeactivationAttempt:(NSUInteger)attempt generation:(NSUInteger)generation
{
    NSTimeInterval delay = attempt <= kDeactivateAttempts ? kDeactivateDelay * attempt : kDeactivateSlowRetry;
    dispatch_time_t when = dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC));
    dispatch_after(when, _audioSessionQueue, ^{
        // A later start (or end) superseded this one
        if (generation != self->_sessionGeneration || !self->_owesDeactivation) {
            return;
        }

        NSError *error = nil;
        BOOL deactivated = [[AVAudioSession sharedInstance]
                            setActive:NO
                            withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation
                            error:&error];
        os_log(TtsLog(), "deactivate attempt %lu: %{public}s error=%ld speaking=%d",
               (unsigned long)attempt, deactivated ? "ok" : "failed", (long)error.code,
               self.synthesizer.isSpeaking);
        if (deactivated) {
            self->_owesDeactivation = NO;
            return;
        }
        if (attempt == kDeactivateAttempts) {
            os_log_error(TtsLog(), "could not deactivate after %lu attempts, retrying slowly: %{public}@",
                         (unsigned long)attempt, error);
        }
        // Usually "busy": the synthesizer's (or another in-app player's) audio still runs.
        // Never give up, as that would leave the other audio ducked.
        [self scheduleDeactivationAttempt:attempt + 1 generation:generation];
    });
}

-(void)utteranceStarted:(AVSpeechUtterance *)utterance
{
    NSNumber *key = [NSNumber numberWithUnsignedLong:utterance.hash];
    bool ducking = _ducking;
    dispatch_async(_audioSessionQueue, ^{
        [self->_speakingUtterances addObject:key];
        // Cancels a deactivation still pending from the previous utterance
        self->_sessionGeneration++;

        if (ducking) {
            NSError *error = nil;
            BOOL activated = [[AVAudioSession sharedInstance] setActive:YES error:&error];
            os_log(TtsLog(), "start %{public}@ activate=%{public}s error=%ld",
                   key, activated ? "ok" : "failed", (long)error.code);
            // Owed even if this failed: the synthesizer activates the session on its own
            self->_owesDeactivation = YES;
        } else {
            os_log(TtsLog(), "start %{public}@ (no ducking)", key);
        }
    });
}

-(void)utteranceEnded:(AVSpeechUtterance *)utterance
{
    NSNumber *key = [NSNumber numberWithUnsignedLong:utterance.hash];
    dispatch_async(_audioSessionQueue, ^{
        [self->_speakingUtterances removeObject:key];
        os_log(TtsLog(), "end %{public}@ remaining=%lu owesDeactivation=%d",
               key, (unsigned long)self->_speakingUtterances.count, self->_owesDeactivation);
        if (self->_speakingUtterances.count == 0 && self->_owesDeactivation) {
            [self scheduleDeactivationAttempt:1 generation:++self->_sessionGeneration];
        }
    });
}

-(void)speechSynthesizer:(AVSpeechSynthesizer *)synthesizer didStartSpeechUtterance:(AVSpeechUtterance *)utterance
{
    if (utterance == _warmUpUtterance) {
        return;
    }
    [self utteranceStarted:utterance];

    [self sendEventWithName:@"tts-start" body:@{@"utteranceId":[NSNumber numberWithUnsignedLong:utterance.hash]}];
}

-(void)speechSynthesizer:(AVSpeechSynthesizer *)synthesizer didFinishSpeechUtterance:(AVSpeechUtterance *)utterance
{
    if (utterance == _warmUpUtterance) {
        return;
    }
    [self utteranceEnded:utterance];

    [self sendEventWithName:@"tts-finish" body:@{@"utteranceId":[NSNumber numberWithUnsignedLong:utterance.hash]}];
}

-(void)speechSynthesizer:(AVSpeechSynthesizer *)synthesizer didPauseSpeechUtterance:(AVSpeechUtterance *)utterance
{
    if (utterance == _warmUpUtterance) {
        return;
    }
    [self utteranceEnded:utterance];

    [self sendEventWithName:@"tts-pause" body:@{@"utteranceId":[NSNumber numberWithUnsignedLong:utterance.hash]}];
}

-(void)speechSynthesizer:(AVSpeechSynthesizer *)synthesizer didContinueSpeechUtterance:(AVSpeechUtterance *)utterance
{
    if (utterance == _warmUpUtterance) {
        return;
    }
    [self utteranceStarted:utterance];

    [self sendEventWithName:@"tts-resume" body:@{@"utteranceId":[NSNumber numberWithUnsignedLong:utterance.hash]}];
}

-(void)speechSynthesizer:(AVSpeechSynthesizer *)synthesizer willSpeakRangeOfSpeechString:(NSRange)characterRange utterance:(AVSpeechUtterance *)utterance
{
    if (utterance == _warmUpUtterance) {
        return;
    }
    [self sendEventWithName:@"tts-progress"
                       body:@{@"location": [NSNumber numberWithUnsignedLong:characterRange.location],
                              @"length": [NSNumber numberWithUnsignedLong:characterRange.length],
                              @"utteranceId": [NSNumber numberWithUnsignedLong:utterance.hash]}];
}

-(void)speechSynthesizer:(AVSpeechSynthesizer *)synthesizer didCancelSpeechUtterance:(AVSpeechUtterance *)utterance
{
    if (utterance == _warmUpUtterance) {
        return;
    }
    [self utteranceEnded:utterance];

    [self sendEventWithName:@"tts-cancel" body:@{@"utteranceId":[NSNumber numberWithUnsignedLong:utterance.hash]}];
}

@end
