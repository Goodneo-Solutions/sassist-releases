# 0.1.2

- Flutter, iOS and macOS: Swift Package Manager support (CocoaPods keeps working); see flutter/CHANGELOG.md. The other SDKs: no change.

# 0.1.1

- iOS and macOS: the core's framework is signed with its bundle identifier `ca.superroute.SAssistCore`, so App Store Connect accepts apps that embed it (0.1.0 was refused with ITMS-90334).

# 0.1.0

- First release of sAssist: remote help in an app — chat, files, voice and the app's screen with the service provider's support staff, end to end encrypted.
- The Android SDK (Kotlin): the help conversation, the phone's screen and voice, and its screen in Jetpack Compose or as an activity, in 14 languages.
- The Android SDK answers help requests too: the staff member's list of requests and the conversation with chat, files, voice, assigning and the visitor's shared screen with pointing and marks.
- The Flutter package answers help requests too: the staff member's list of requests and the conversation with chat, files, voice and the visitor's shared screen.
- The web SDK (`@superrouteca/sassist`): the help conversation for the person asking and for the staff member answering — chat, files, voice, the shared screen with the staff's pointer and marks, assigning, and the grant for full control — as headless classes and as custom elements, in 14 languages; the core as WebAssembly.
- The iOS SDK (Swift) answers help requests too: the staff member's list of requests and the conversation with chat, files, voice and the visitor's shared screen with pointing and marks by touch.
- Every SDK answers help requests over the Open Platform's partner surface too, with a staff app's token: `SAssist.staffPartner(…)` and `SAssist.staffPartnerFor(…)` beside `SAssist.staff(…)`; a file's link opens through its signed download address when the answer has one.
- The React Native package (`@superrouteca/sassist-react-native`): the help screen for the person asking and the staff desk for the staff member answering, from the Android and iOS SDKs, with their events (state, new staff messages, the end; new requests and the grant for full control) and the staff pointer drawn over the app while its screen is shared.
- The Flutter package runs on macOS, Windows and Linux as well as on phones, for the person asking and for the staff member answering: chat, files, voice and the shared screen; the app's window can be shared from macOS.
