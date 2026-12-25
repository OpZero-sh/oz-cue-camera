# OZ Cue Camera

A native iPhone Duo camera. Frame on the inner display and loop a clip from Photos (or a built-in dancing star, smile, bouncing ball, or rainbow) on the subject-facing display. Full-screen, 4:3, 16:9 and square framing rotate with the device; rear-camera pinch zoom, supported flash modes, timer, last-shot preview, tap-to-focus, tap-to-track faces, scene/selfie/lens selection, exposure compensation, grid, and supported focus/exposure lock are available in the build 4 source. See the [App Store release checklist](APP_STORE_RELEASE.md) for physical device acceptance and remaining launch work.

## Build and run

Open DuoCue.xcodeproj in Xcode 27.3 or later. Select your own signing team and bundle identifier, then run on an iPhone Duo with iOS 27.1 or later. The real outer display and rear camera require a physical device. Leave orientation lock off to test landscape.

## Build validation

The GitHub Actions workflow checks geometry and compiles the unsigned iOS simulator target. A successful simulator build does not prove physical camera, outer display, or cloud upload behavior.

## Photo destinations

Apple Photos is the default. OZ Photos is an optional second destination, off by default. Connect through Apple's browser sign-in sheet and enable additional saves in the cloud menu. Imported cue clips stay in app-local temporary storage; enabling additional saves only sends the photos you capture, not the cue clip. The hosted OZ Camera gallery is not yet the same library.

## Device smoke test

1. In landscape with OZ Photos off, frame a test card at the edges, take a photo, and confirm its orientation and crop match the preview.
2. In portrait, select an outer-screen cue and tap one of two detected faces. Verify the outer cue and watch whether the selected box follows the face.
3. Lock focus/exposure in camera settings, then tap to unlock and repeat after changing lens. Background during countdown, return, and take a photo. Deny Photos saving once and grant in Settings to test retry.
4. Optionally connect your OZ account, enable the second destination, and verify one synthetic shot appears in both Apple Photos and OZ Photos.
