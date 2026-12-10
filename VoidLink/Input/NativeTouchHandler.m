//
//  NativeTouchHandler.m
//  VoidLink
//
//  Created by True砖家 on 2024/6/1.
//  Copyright © 2024 True砖家 on Bilibili. All rights reserved.
//

#import <Foundation/Foundation.h>
#import "NativeTouchHandler.h"
#import "NativeTouchPointer.h"
#import "OnScreenControls.h"
#import "StreamView.h"
#import "VoidLink-Swift.h"

#include <Limelight.h>

// Native touch with desktop gestures ("Passthrough Gestures" in native touch mode).
// One finger stays a real touch contact. Two fingers that land together become mouse input instead,
// because many desktop apps (terminals, X11 apps) don't understand touch:
//   two-finger tap -> right click between the fingers, two-finger pan -> wheel scroll, pinch -> Ctrl+wheel zoom.
typedef NS_ENUM(NSInteger, HybridGestureState) {
    HybridGestureNone,      // plain native touch
    HybridGesturePending,   // two fingers down: native moves are held back until it is a tap or a pan
    HybridGestureActive,    // converted to wheel scroll / zoom
    HybridGestureConsumed,  // gesture handled: ignore every finger until all of them are lifted
};

static const CFTimeInterval kHybridSecondFingerWindow = 0.30; // the 2nd finger must land this soon after the 1st
static const CFTimeInterval kHybridTapMaxDuration = 0.35;     // longer two-finger holds stay native touch
static const CGFloat kHybridMoveThreshold = 10.0;             // points of travel that turn a tap into a pan

@implementation NativeTouchHandler {
    __weak StreamView* streamView;
    bool activateCoordSelector;
    bool singleTouchDisabled;
    CGFloat pointerVelocityDividerLocationByPoints;
    
    bool asyncNativeTouch;
    unsigned int touchDownQos;
    unsigned int touchMoveQos;
    unsigned int touchEndQos;
    
    // Use a Dictionary to store UITouch object's memory address as key, and pointerId as value,字典存放UITouch对象地址和pointerId映射关系
    // pointerId will be generated from a pre-defined pool
    // Use a NSSet store active pointerId,
    NSMutableDictionary *pointerIdDict; //pointerId Dict for active touches.
    NSMutableSet<NSNumber *> *activePointerIds; //pointerId Set for active touches.
    NSMutableSet<NSNumber *> *pointerIdPool; //pre-defined pool of pointerIds.
    dispatch_queue_t touchQueue;
    NSMutableSet *blacklistedTouches;
    
    bool trackPointEnabled;
    NSMutableArray<CAShapeLayer *> * trackPointPool; //pre-defined pool of pointerIds.

    NSMutableDictionary *pointerObjDict;

    CGFloat slideGestureVerticalThreshold;
    CGFloat screenWidthWithThreshold;
    CGFloat _edgeTolerance;

    // Desktop gestures; touched on the main thread only (native contacts are still sent on touchQueue).
    bool hybridGesturesEnabled;
    RelativeTouchGestureHandler *gestureHandler;
    HybridGestureState hybridState;
    NSMutableSet<UITouch *> *liveStreamTouches;      // finger touches currently down on the stream
    NSMutableSet<UITouch *> *gestureTouches;         // fingers that belong to the current gesture
    NSMutableDictionary<NSNumber *, NSValue *> *gestureStartLocations;
    __weak UITouch *firstTouch;
    CGPoint firstTouchStartLocation;
    CFTimeInterval firstTouchTime;
    CFTimeInterval gestureStartTime;
}

- (id)initWithView:(StreamView*)view settings:(TemporarySettings*)settings profile:(OSCProfile* )profile{
    self = [super init];
    self->streamView = view;
    self->activateCoordSelector = profile.pointerVelocityModeDivider != 1.0;

    self->touchQueue = dispatch_queue_create("com.voidlink.native-touch",
        dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
    self->pointerIdDict = [NSMutableDictionary dictionary];
    self->pointerIdPool = [NSMutableSet set];
    self->trackPointEnabled = settings.touchPointTracking;
    self->trackPointPool = [NSMutableArray array];
    for (uint8_t i = 0; i <= 10; i++) { //ipadOS supports upto 11 finger touches
        [self->pointerIdPool addObject:@(i)];
        [self->trackPointPool addObject:[GraphicUtils makeTouchTrackpointIn:streamView]];
    }

    self->activePointerIds = [NSMutableSet set];
    self->blacklistedTouches = [NSMutableSet set];
        
    self->asyncNativeTouch = settings.asyncNativeTouchPriority.intValue != TouchEventPriorityEnumAsyncNativeTouchOff;
    
    switch(settings.asyncNativeTouchPriority.intValue){
        case TouchEventPriorityEnumTouchDownPriority: // deprecated by GUI
            touchDownQos = QOS_CLASS_USER_INTERACTIVE;
            touchMoveQos = QOS_CLASS_USER_INITIATED;
            touchEndQos = QOS_CLASS_USER_INITIATED;
            break;
        case TouchEventPriorityEnumTouchMovePriority: // deprecated by GUI
            touchDownQos = QOS_CLASS_USER_INITIATED;
            touchMoveQos = QOS_CLASS_USER_INTERACTIVE;
            touchEndQos = QOS_CLASS_USER_INITIATED;
            break;
        case TouchEventPriorityEnumEqualPriority: // equals to async touch is true now
            touchDownQos = QOS_CLASS_USER_INTERACTIVE;
            touchMoveQos = QOS_CLASS_USER_INTERACTIVE;
            touchEndQos = QOS_CLASS_USER_INITIATED;
            break;
        default: break;
    }
    
    
    self->pointerObjDict = [NSMutableDictionary dictionary];
    
    _edgeTolerance = settings.edgeSlidingSensitivity.floatValue;
    slideGestureVerticalThreshold = CGRectGetHeight([[PublicUtils currentScreen] bounds]) * 0.4;
    screenWidthWithThreshold = CGRectGetWidth([[PublicUtils currentScreen] bounds]) - _edgeTolerance;

    self->pointerVelocityDividerLocationByPoints = self->streamView.bounds.size.width * profile.pointerVelocityModeDivider;
    
    [NativeTouchPointer initContextWithView:self->streamView profile:profile];
    //_touchesCapturedByOnScreenButtons = [[NSMutableSet alloc] init];

    self->hybridGesturesEnabled = settings.passthroughGestures;
    if (self->hybridGesturesEnabled) {
        // Absolute mode gives plain wheel scroll and Ctrl+wheel pinch, never viewport zoom.
        self->gestureHandler = [[RelativeTouchGestureHandler alloc] initWithStreamView:view touchMode:TouchModeAbsolute settings:settings];
    }
    self->hybridState = HybridGestureNone;
    self->liveStreamTouches = [NSMutableSet set];
    self->gestureTouches = [NSMutableSet set];
    self->gestureStartLocations = [NSMutableDictionary dictionary];
    return self;
}

- (CGPoint)adjustCoordinatesForVideoArea:(CGPoint)point geometry:(StreamInputGeometry)geometry {
    CGRect streamViewBounds = geometry.bounds;
    // These are now relative to the StreamView, however we need to scale them
    // further to make them relative to the actual video portion.
    float x = point.x - streamViewBounds.origin.x;
    float y = point.y - streamViewBounds.origin.y;
    
    // For some reason, we don't seem to always get to the bounds of the window
    // so we'll subtract 1 pixel if we're to the left/below of the origin and
    // and add 1 pixel if we're to the right/above. It should be imperceptible
    // to the user but it will allow activation of gestures that require contact
    // with the edge of the screen (like Aero Snap).
    if (x < streamViewBounds.size.width / 2) {
        x--;
    }
    else {
        x++;
    }
    if (y < streamViewBounds.size.height / 2) {
        y--;
    }
    else {
        y++;
    }
    
    // This logic mimics what iOS does with AVLayerVideoGravityResizeAspect
    CGSize videoSize = geometry.videoRect.size;
    CGPoint videoOrigin = CGPointMake(streamViewBounds.size.width / 2 - videoSize.width / 2,
                                      streamViewBounds.size.height / 2 - videoSize.height / 2);
    
    // Confine the cursor to the video region. We don't just discard events outside
    // the region because we won't always get one exactly when the mouse leaves the region.
    return CGPointMake(MIN(MAX(x, videoOrigin.x), videoOrigin.x + videoSize.width) - videoOrigin.x,
                       MIN(MAX(y, videoOrigin.y), videoOrigin.y + videoSize.height) - videoOrigin.y);
}


- (uint16_t)getRotationFromAzimuthAngle:(float)azimuthAngle {
    // iOS reports azimuth of 0 when the stylus is pointing west, but Moonlight expects
    // rotation of 0 to mean the stylus is pointing north. Rotate the azimuth angle
    // clockwise by 90 degrees to convert from iOS to Moonlight rotation conventions.
    int32_t rotationAngle = (azimuthAngle - M_PI_2) * (180.f / M_PI);
    if (rotationAngle < 0) {
        rotationAngle += 360;
    }
    return (uint16_t)rotationAngle;
}

// generate & populate pointerId into NSDict & NSSet, called in touchesBegan
- (BOOL)handleTouchDown:(UITouch*)touch{
    StreamView *view = streamView;
    if (!view) return NO;
    //populate pointerId
    NSNumber* touchAddrObj = @((uintptr_t)touch);
    if (pointerIdDict[touchAddrObj]) return NO;
    NSMutableSet<NSNumber *> *unassignedPointerIds = [pointerIdPool mutableCopy];
    [unassignedPointerIds minusSet:activePointerIds];
    NSNumber *pointerIdObj = unassignedPointerIds.anyObject;
    if (!pointerIdObj) return NO;
    [pointerIdDict setObject:pointerIdObj forKey:touchAddrObj];
    [activePointerIds addObject:pointerIdObj];
    
    //check if touch point is spawned on the left or right upper half screen edges, event to remote PC. this is for better handling in-stream slide gesture
    CGPoint initialPoint = [touch locationInView:view];
    CGRect bounds = view.bounds;
    slideGestureVerticalThreshold = CGRectGetHeight(bounds) * 0.4;
    screenWidthWithThreshold = CGRectGetWidth(bounds) - _edgeTolerance;
    if(initialPoint.y < slideGestureVerticalThreshold && (initialPoint.x < _edgeTolerance || initialPoint.x > screenWidthWithThreshold)) {
        [blacklistedTouches addObject:touchAddrObj];
    }
    return YES;
}

// remove pointerId in touchesEnded or touchesCancelled
- (void)removePointerId:(UITouch*)touch{
    NSNumber* touchAddrObj = @((uintptr_t)touch);
    NSNumber* pointerIdObj = [pointerIdDict objectForKey:touchAddrObj];
    if(pointerIdObj != nil){
        [activePointerIds removeObject:pointerIdObj];
        [pointerIdDict removeObjectForKey:touchAddrObj];
        // if([excludedPointerIds containsObject:pointerIdObj]) [excludedPointerIds removeObject:pointerIdObj]; // remove pointer id from excludedPointerId NSSet
    }
}

// 从字典中获取UITouch事件对应的pointerId
// called in method of sendTouchEvent
- (NSNumber *)retrievePointerIdFromDict:(UITouch *)touch {
    return pointerIdDict[@((uintptr_t)touch)];
}

- (void)sendTouchEvent:(UITouch *)touch pointerId:(uint8_t)pointerId type:(uint8_t)touchType {
    StreamView *view = streamView;
    if (!view || [blacklistedTouches containsObject:@((uintptr_t)touch)]) return;

    CGPoint targetCoords = activateCoordSelector ? [self selectCoordsFor:touch] : [touch locationInView:view];
    StreamInputGeometry geometry = view.inputGeometry;
    CGSize videoSize = geometry.videoRect.size;
    if (videoSize.width <= 0 || videoSize.height <= 0) return;
    CGPoint location = [self adjustCoordinatesForVideoArea:targetCoords geometry:geometry];
    CGFloat normalizedX = location.x / videoSize.width;
    CGFloat normalizedY = location.y / videoSize.height;

    NativeTouchPointer *pointer = [self getPointerObjFromDict:touch];
    if (touchType == LI_TOUCH_EVENT_MOVE && pointer.needResetCoords) {
        LiSendTouchEvent(LI_TOUCH_EVENT_UP, pointerId, normalizedX, normalizedY, 0, 0, 0, 0);
        LiSendTouchEvent(LI_TOUCH_EVENT_DOWN, pointerId, 0.3, 0.4, 0, 0, 0, 0);
    } else {
        CGFloat pressure = (touch.force / touch.maximumPossibleForce) / sin(touch.altitudeAngle);
        LiSendTouchEvent(touchType, pointerId, normalizedX, normalizedY, isfinite(pressure) ? pressure : 0,
                         0.0f, 0.0f, [self getRotationFromAzimuthAngle:[touch azimuthAngleInView:view]]);
    }
}

- (BOOL)shouldSendContactUpdateForEvent:(UIEvent *)event {
    StreamView *view = streamView;
    return view && (!singleTouchDisabled || [UITouchUtil touchesIn:view from:event].count == 2)
        && !(PencilHandler.pencilPausesNativeTouch && PencilHandler.isDrawing);
}

- (NSSet *)streamTouchesFrom:(NSSet *)touches ending:(BOOL)ending {
    NSMutableSet *streamTouches = [touches mutableCopy];
    NSMutableSet *captured = OnScreenControls.touchesCapturedByOnScreenControls;
    if (captured) {
        [streamTouches minusSet:captured];
        if (ending) [captured minusSet:touches];
    }
    return streamTouches;
}

- (void)updateTrackPoint:(NSNumber *)pointerId position:(CGPoint)position phase:(uint8_t)touchType {
    if (!trackPointEnabled) return;
    CAShapeLayer *layer = trackPointPool[pointerId.unsignedIntegerValue];
    dispatch_async(dispatch_get_main_queue(), ^{
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        if (touchType != LI_TOUCH_EVENT_UP) layer.position = position;
        if (touchType != LI_TOUCH_EVENT_MOVE) layer.hidden = touchType == LI_TOUCH_EVENT_UP;
        [CATransaction commit];
    });
}

#pragma mark - Desktop gestures (main thread)

- (CGFloat)gestureTravel {
    StreamView *view = streamView;
    if (!view) return 0;
    CGFloat travel = 0;
    for (UITouch *touch in gestureTouches) {
        NSValue *start = gestureStartLocations[@((uintptr_t)touch)];
        if (!start) continue;
        CGPoint s = start.CGPointValue, p = [touch locationInView:view];
        travel = MAX(travel, hypot(p.x - s.x, p.y - s.y));
    }
    return travel;
}

- (BOOL)firstFingerStayedPut {
    UITouch *first = firstTouch;
    StreamView *view = streamView;
    if (!first || !view) return NO;
    CGPoint p = [first locationInView:view];
    return hypot(p.x - firstTouchStartLocation.x, p.y - firstTouchStartLocation.y) < kHybridMoveThreshold;
}

// Midpoint of the gesture fingers in video coordinates. Wheel and button events go to whatever is under
// the mouse pointer, and native touches never move it, so the pointer is moved there first.
- (BOOL)gestureCursorTarget:(CGPoint *)location videoSize:(CGSize *)videoSize {
    StreamView *view = streamView;
    if (!view || gestureTouches.count == 0) return NO;
    CGFloat sumX = 0, sumY = 0;
    for (UITouch *touch in gestureTouches) {
        CGPoint p = [touch locationInView:view];
        sumX += p.x;
        sumY += p.y;
    }
    StreamInputGeometry geometry = view.inputGeometry;
    CGSize size = geometry.videoRect.size;
    if (size.width <= 0 || size.height <= 0) return NO;
    CGPoint midpoint = CGPointMake(sumX / gestureTouches.count, sumY / gestureTouches.count);
    *location = [self adjustCoordinatesForVideoArea:midpoint geometry:geometry];
    *videoSize = size;
    return YES;
}

// Ends the native contacts of the gesture fingers and keeps them from sending anything else.
// Runs on touchQueue after any contact updates that are already queued.
- (void)cancelNativeContactsForGesture {
    NSSet<UITouch *> *touches = [gestureTouches copy];
    dispatch_async(touchQueue, ^{
        for (UITouch *touch in touches) {
            NSNumber *key = @((uintptr_t)touch);
            NSNumber *pointerId = [self retrievePointerIdFromDict:touch];
            if (pointerId && ![self->blacklistedTouches containsObject:key]) {
                LiSendTouchEvent(LI_TOUCH_EVENT_CANCEL, pointerId.unsignedCharValue, 0, 0, 0, 0, 0, 0);
                [self updateTrackPoint:pointerId position:CGPointZero phase:LI_TOUCH_EVENT_UP];
            }
            [self->blacklistedTouches addObject:key];
        }
    });
}

- (void)resetHybridGesture {
    hybridState = HybridGestureNone;
    [gestureTouches removeAllObjects];
    [gestureStartLocations removeAllObjects];
}

- (void)hybridTouchesBegan:(NSSet *)streamTouches {
    if (!hybridGesturesEnabled) return;
    [gestureHandler stopInertialScroll];
    StreamView *view = streamView;
    CFTimeInterval now = CACurrentMediaTime();
    NSMutableSet<UITouch *> *newFingers = [NSMutableSet set];
    for (UITouch *touch in streamTouches) {
        if (touch.type != UITouchTypeDirect) continue; // the Pencil keeps its native path
        [newFingers addObject:touch];
        [liveStreamTouches addObject:touch];
        if (liveStreamTouches.count == 1) {
            firstTouch = touch;
            firstTouchStartLocation = [touch locationInView:view];
            firstTouchTime = now;
        }
    }
    if (newFingers.count == 0) return;

    switch (hybridState) {
        case HybridGestureNone:
            // Only two fingers that land together are a gesture; a finger added to an ongoing touch stays native.
            if (liveStreamTouches.count == 2 && !singleTouchDisabled
                && now - firstTouchTime <= kHybridSecondFingerWindow && [self firstFingerStayedPut]) {
                hybridState = HybridGesturePending;
                gestureStartTime = now;
                [gestureTouches setSet:liveStreamTouches];
                [gestureStartLocations removeAllObjects];
                for (UITouch *touch in gestureTouches) {
                    gestureStartLocations[@((uintptr_t)touch)] = [NSValue valueWithCGPoint:[touch locationInView:view]];
                }
            }
            break;
        case HybridGesturePending:
            // A third finger: leave it all to the host as plain touches (system gestures etc.).
            [self resetHybridGesture];
            break;
        case HybridGestureActive:
        case HybridGestureConsumed:
            [gestureTouches unionSet:newFingers]; // swallowed until every finger is lifted
            break;
    }
}

- (void)hybridTouchesMoved:(UIEvent *)event {
    if (!hybridGesturesEnabled) return;
    if (hybridState == HybridGesturePending && [self gestureTravel] >= kHybridMoveThreshold) {
        hybridState = HybridGestureActive;
        [self cancelNativeContactsForGesture];
        CGPoint location;
        CGSize videoSize;
        if ([self gestureCursorTarget:&location videoSize:&videoSize]) {
            LiSendMousePositionEvent((short)location.x, (short)location.y, (short)videoSize.width, (short)videoSize.height);
        }
    }
    if (hybridState == HybridGestureActive) {
        [gestureHandler handleGestureWith:event];
    }
}

- (void)hybridTouchesEnded:(NSSet *)streamTouches {
    if (!hybridGesturesEnabled) return;
    BOOL gestureFingerLifted = NO;
    for (UITouch *touch in streamTouches) {
        [liveStreamTouches removeObject:touch];
        if ([gestureTouches containsObject:touch]) gestureFingerLifted = YES;
    }

    if (gestureFingerLifted) {
        switch (hybridState) {
            case HybridGesturePending:
                if (CACurrentMediaTime() - gestureStartTime <= kHybridTapMaxDuration
                    && [self gestureTravel] < kHybridMoveThreshold) {
                    // Two-finger tap: right click between the fingers, after the native contacts are cancelled.
                    [self cancelNativeContactsForGesture];
                    CGPoint location;
                    CGSize videoSize;
                    if ([self gestureCursorTarget:&location videoSize:&videoSize]) {
                        dispatch_async(touchQueue, ^{
                            LiSendMousePositionEvent((short)location.x, (short)location.y, (short)videoSize.width, (short)videoSize.height);
                            LiSendMouseButtonEvent(BUTTON_ACTION_PRESS, BUTTON_RIGHT);
                            LiSendMouseButtonEvent(BUTTON_ACTION_RELEASE, BUTTON_RIGHT);
                        });
                    }
                    hybridState = HybridGestureConsumed;
                } else {
                    // A long two-finger hold was ordinary multi-touch: its contacts simply continue and end natively.
                    [self resetHybridGesture];
                }
                break;
            case HybridGestureActive:
                [gestureHandler endGestureWithStartInertialScroll:YES];
                hybridState = HybridGestureConsumed;
                break;
            default:
                break;
        }
    }
    if (liveStreamTouches.count == 0) [self resetHybridGesture];
}

// Touches whose native contact must not start (fingers added to a gesture that is already handled).
- (NSSet *)hybridTouchesWithoutNativeDown {
    return (hybridState == HybridGestureActive || hybridState == HybridGestureConsumed) ? [gestureTouches copy] : [NSSet set];
}

// Touches whose native moves are held back while a gesture is pending or handled.
- (NSSet *)hybridTouchesWithoutNativeMove {
    return hybridState != HybridGestureNone ? [gestureTouches copy] : [NSSet set];
}

#pragma mark - Touch events

- (void)touchesBegan:(NSSet *)touches withEvent:(UIEvent *)event {
    NSSet *streamTouches = [self streamTouchesFrom:touches ending:NO];
    BOOL shouldSend = [self shouldSendContactUpdateForEvent:event];
    [self hybridTouchesBegan:streamTouches];
    NSSet *noNativeDown = [self hybridTouchesWithoutNativeDown];
    dispatch_async(touchQueue, ^{
        for (UITouch *touch in streamTouches) {
            if (![self handleTouchDown:touch]) continue;
            NSNumber *pointerId = [self retrievePointerIdFromDict:touch];
            if (self->activateCoordSelector) [self populatePointerObjIntoDict:touch];
            if ([noNativeDown containsObject:touch]) {
                [self->blacklistedTouches addObject:@((uintptr_t)touch)];
                continue;
            }
            if (shouldSend) [self sendTouchEvent:touch pointerId:pointerId.unsignedCharValue type:LI_TOUCH_EVENT_DOWN];
            if (self->trackPointEnabled) {
                [self updateTrackPoint:pointerId position:[touch locationInView:self->streamView] phase:LI_TOUCH_EVENT_DOWN];
            }
        }
    });
}

- (void)touchesMoved:(NSSet *)touches withEvent:(UIEvent *)event {
    NSSet *streamTouches = [self streamTouchesFrom:touches ending:NO];
    BOOL shouldSend = [self shouldSendContactUpdateForEvent:event];
    [self hybridTouchesMoved:event];
    NSSet *noNativeMove = [self hybridTouchesWithoutNativeMove];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 0), touchQueue, ^{
        for (UITouch *touch in streamTouches) {
            NSNumber *pointerId = [self retrievePointerIdFromDict:touch];
            if (!pointerId) continue;
            if (self->activateCoordSelector) [self updatePointerObjInDict:touch];
            if (shouldSend && ![noNativeMove containsObject:touch]) [self sendTouchEvent:touch pointerId:pointerId.unsignedCharValue type:LI_TOUCH_EVENT_MOVE];
            [[self getPointerObjFromDict:touch] doesNeedResetCoords];
            if (self->trackPointEnabled) {
                [self updateTrackPoint:pointerId position:[touch locationInView:self->streamView] phase:LI_TOUCH_EVENT_MOVE];
            }
        }
    });
}

- (void)touchesEnded:(NSSet *)touches withEvent:(UIEvent *)event {
    NSSet *streamTouches = [self streamTouchesFrom:touches ending:YES];
    [self hybridTouchesEnded:streamTouches]; // before the queue block: a cancelled contact must not send UP
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 0), touchQueue, ^{
        for (UITouch *touch in streamTouches) {
            NSNumber *pointerId = [self retrievePointerIdFromDict:touch];
            if (!pointerId) continue;
            [self sendTouchEvent:touch pointerId:pointerId.unsignedCharValue type:LI_TOUCH_EVENT_UP];
            [self updateTrackPoint:pointerId position:CGPointZero phase:LI_TOUCH_EVENT_UP];
            [self removePointerId:touch];
            if (self->activateCoordSelector) [self removePointerObjFromDict:touch];
            [self->blacklistedTouches removeObject:@((uintptr_t)touch)];
        }
    });
}

- (void)touchesCancelled:(NSSet *)touches withEvent:(UIEvent *)event {
    [self touchesEnded:touches withEvent:event];
}

- (void)populatePointerObjIntoDict:(UITouch*)touch{
    NativeTouchPointer* pointer = [[NativeTouchPointer alloc] initWithTouch:touch];
    pointer.useRelativeCoords = pointer.initialPoint.x > pointerVelocityDividerLocationByPoints;
    [pointerObjDict setObject:pointer forKey:@((uintptr_t)touch)];
}

- (NativeTouchPointer* )getPointerObjFromDict:(UITouch*)touch{
    return [pointerObjDict objectForKey:@((uintptr_t)touch)];
}

- (void)removePointerObjFromDict:(UITouch*)touch{
    NSNumber* touchAddrObj = @((uintptr_t)touch);
    NativeTouchPointer* pointer = [pointerObjDict objectForKey:touchAddrObj];
    if(pointer != nil){
        [pointerObjDict removeObjectForKey:touchAddrObj];
    }
}

- (void)updatePointerObjInDict:(UITouch *)touch{
    [[pointerObjDict objectForKey:@((uintptr_t)touch)] updatePointerCoords:touch];
}

- (CGPoint)selectCoordsFor:(UITouch *)touch{
    NativeTouchPointer *pointer = [pointerObjDict objectForKey:@((uintptr_t)touch)];
    if(pointer == nil) return CGPointMake(0, 0);
    return pointer.useRelativeCoords ? pointer.latestRelativePoint : pointer.latestPoint;
}

- (void)setAllowSingleTouchEnabled:(BOOL)enabled{
    singleTouchDisabled = !enabled;
}

- (void)dealloc{
    NSLog(@"dealloc nativeTouchHanlder %f", CACurrentMediaTime());
    pointerIdDict = nil;
    activePointerIds = nil;
    pointerIdPool= nil;
    blacklistedTouches = nil;
    NSArray<CAShapeLayer *> *layers = trackPointPool;
    void (^removeLayers)(void) = ^{
        for (CAShapeLayer *layer in layers) {
            [layer removeFromSuperlayer];
        }
    };
    if (NSThread.isMainThread) {
        removeLayers();
    } else {
        dispatch_async(dispatch_get_main_queue(), removeLayers);
    }
    pointerObjDict = nil;
}

@end
