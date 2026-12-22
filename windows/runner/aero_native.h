#ifndef RUNNER_AERO_NATIVE_H_
#define RUNNER_AERO_NATIVE_H_

#include <flutter/binary_messenger.h>

// Registers the "aero/pc" channel: open windows, PC health, which apps use
// the microphone, and meeting recording (PC sound + microphone to one WAV).
void RegisterAeroNative(flutter::BinaryMessenger* messenger);

// Finishes any recording so the file is complete before the app closes.
void ShutdownAeroNative();

#endif  // RUNNER_AERO_NATIVE_H_
