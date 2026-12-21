// SPDX-License-Identifier: AGPL-3.0-or-later
#ifndef RUNNER_SPELL_CHECK_CHANNEL_H_
#define RUNNER_SPELL_CHECK_CHANNEL_H_

#include <flutter/binary_messenger.h>
#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>
#include <spellcheck.h>
#include <wrl/client.h>

#include <memory>
#include <string>
#include <unordered_map>

// Native Windows offline spell-checking bridge using Win32 COM ISpellChecker.
// Strictly read-only (never modifies %APPDATA%\Microsoft\Spelling), making it
// safe for Portable mode on USB sticks with zero host traces.
class SpellCheckChannel {
 public:
  explicit SpellCheckChannel(flutter::BinaryMessenger* messenger);
  ~SpellCheckChannel();

 private:
  void HandleMethodCall(
      const flutter::MethodCall<flutter::EncodableValue>& call,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);

  Microsoft::WRL::ComPtr<ISpellChecker> GetCheckerForLocale(
      const std::string& locale_utf8);

  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel_;
  Microsoft::WRL::ComPtr<ISpellCheckerFactory> factory_;
  std::unordered_map<std::wstring, Microsoft::WRL::ComPtr<ISpellChecker>>
      checkers_;
};

#endif  // RUNNER_SPELL_CHECK_CHANNEL_H_
