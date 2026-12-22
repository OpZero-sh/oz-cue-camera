# OZ Cue Camera

A native iPhone Duo camera. Frame on the inner display and loop a clip from Photos (or an animated star) on the subject-facing display. The camera uses full-screen framing in portrait and landscape, with tap-to-focus and tap-to-track detected faces.

## Build and run

Open DuoCue.xcodeproj in Xcode 27.3 or later. Select your own signing team and bundle identifier, then run on an iPhone Duo with iOS 27.1 or later. The real outer display and rear camera require a physical device. Leave orientation lock off to test landscape.

## Photo destinations

Apple Photos is the default. OZ Photos is an optional second destination, off by default. Connect through Apple's browser sign-in sheet and enable additional saves in the cloud menu. Imported cue clips stay in app-local temporary storage; enabling additional saves only sends the photos you capture, not the cue clip. The hosted OZ Camera gallery is not yet the same library.

## Device smoke test

1. In landscape with OZ Photos off, frame a test card at the edges, take a photo, and confirm its orientation and crop match the preview.
2. In portrait, select an outer-screen cue and tap one of two detected faces. Verify the outer cue and watch whether the selected box follows the face.
3. Optionally connect your OZ account, enable the second destination, and verify one synthetic shot appears in both Apple Photos and OZ Photos.
