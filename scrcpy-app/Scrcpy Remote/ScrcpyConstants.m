//
//  ScrcpyConstants.m
//  Scrcpy Remote
//
//  Created by Claude on 6/19/25.
//

#import "ScrcpyConstants.h"

// MARK: - Icon Constants

// System Icon Names (Uniform Minimalist Outline SF Symbols)
NSString * const kIconCapsuleHandle = @"circle.inset.filled";
NSString * const kIconBackButton = @"chevron.backward";
NSString * const kIconHomeButton = @"house";
NSString * const kIconSwitchButton = @"square.on.square";
NSString * const kIconKeyboardButton = @"keyboard";
NSString * const kIconRotateButton = @"rotate.right";
NSString * const kIconStatsButton = @"speedometer";
NSString * const kIconShortcutsButton = @"command";
NSString * const kIconScrollStripButton = @"arrow.up.and.down.circle";
NSString * const kIconActionsButton = @"ellipsis.circle";
NSString * const kIconDisconnectButton = @"power";
NSString * const kIconClipboardSyncButton = @"doc.on.clipboard";

// UserDefaults Keys
NSString * const kUserDefaultsPositionRatioX = @"ScrcpyMenuPositionRatioX";
NSString * const kUserDefaultsPositionRatioY = @"ScrcpyMenuPositionRatioY";

// Notification Names
NSString * const kNotificationVNCDrag = @"ScrcpyVNCDragNotification";
NSString * const kNotificationVNCDragOffset = @"ScrcpyVNCDragOffsetNotification";
NSString * const kNotificationVNCMouseEvent = @"ScrcpyVNCMouseEventNotification";
NSString * const kNotificationVNCScrollEvent = @"ScrcpyVNCScrollEventNotification";
NSString * const kNotificationVNCKeyboardEvent = @"ScrcpyVNCKeyboardEventNotification";
NSString * const kNotificationVNCClipboardSynced = @"ScrcpyVNCClipboardSyncedNotification";
NSString * const kNotificationVNCSyncClipboardRequest = @"ScrcpyVNCSyncClipboardRequestNotification";
NSString * const kNotificationVNCClearCandidateModifiers = @"ScrcpyVNCClearCandidateModifiersNotification";
NSString * const kNotificationVNCModifierStateUpdated = @"ScrcpyVNCModifierStateUpdatedNotification";
NSString * const kNotificationVNCNextKeyAlreadyCombined = @"ScrcpyVNCNextKeyAlreadyCombinedNotification";
NSString * const kNotificationRDPViewportChanged = @"ScrcpyRDPViewportChangedNotification";

// Device Types
NSString * const kDeviceTypeVNC = @"vnc";
NSString * const kDeviceTypeADB = @"adb";
NSString * const kDeviceTypeRDP = @"rdp";

// Mouse Event Types
NSString * const kMouseEventTypeMove = @"mouseMove";
NSString * const kMouseEventTypeDragStart = @"mouseDragStart";
NSString * const kMouseEventTypeDrag = @"mouseDrag";
NSString * const kMouseEventTypeDragEnd = @"mouseDragEnd";
NSString * const kMouseEventTypeClick = @"mouseClick";
NSString * const kMouseEventTypeScroll = @"mouseScroll";

// Keyboard Event Types
NSString * const kKeyboardEventTypeKeyDown = @"keyDown";
NSString * const kKeyboardEventTypeKeyUp = @"keyUp";
NSString * const kKeyboardEventTypeTextInput = @"textInput";

// Drag States
NSString * const kDragStateBegan = @"began";
NSString * const kDragStateChanged = @"changed";
NSString * const kDragStateEnded = @"ended";
NSString * const kDragStateCancelled = @"cancelled";

// Dictionary Keys
NSString * const kKeyState = @"state";
NSString * const kKeyLocation = @"location";
NSString * const kKeyViewSize = @"viewSize";
NSString * const kKeyOffset = @"offset";
NSString * const kKeyNormalizedOffset = @"normalizedOffset";
NSString * const kKeyZoomScale = @"zoomScale";
NSString * const kKeyType = @"type";
NSString * const kKeyIsRightClick = @"isRightClick";
NSString * const kKeyIsEmpty = @"isEmpty";

// Keyboard Event Keys
NSString * const kKeyKeyCode = @"keyCode";
NSString * const kKeyText = @"text";
NSString * const kKeyModifiers = @"modifiers";

// Button Type Names
NSString * const kButtonTypeBack = @"back";
NSString * const kButtonTypeHome = @"home";
NSString * const kButtonTypeSwitch = @"switch";
NSString * const kButtonTypeKeyboard = @"keyboard";
NSString * const kButtonTypeActions = @"actions";
NSString * const kButtonTypeDisconnect = @"disconnect";
NSString * const kButtonTypeUnknown = @"unknown";

// Log Labels
NSString * const kLogLabelRight = @"Right";
NSString * const kLogLabelLeft = @"Left";
