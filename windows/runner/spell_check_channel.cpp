// SPDX-License-Identifier: AGPL-3.0-or-later
#include "spell_check_channel.h"

#include <flutter/standard_method_codec.h>
#include <windows.h>

#include <algorithm>
#include <set>
#include <vector>

namespace {

std::wstring Utf8ToWide(const std::string& utf8) {
  if (utf8.empty()) return L"";
  int needed = MultiByteToWideChar(
      CP_UTF8, 0, utf8.data(), static_cast<int>(utf8.size()), nullptr, 0);
  if (needed <= 0) return L"";
  std::wstring out(static_cast<size_t>(needed), L'\0');
  MultiByteToWideChar(CP_UTF8, 0, utf8.data(), static_cast<int>(utf8.size()),
                      out.data(), needed);
  return out;
}

std::string WideToUtf8(const wchar_t* wide) {
  if (!wide || *wide == L'\0') return "";
  int needed =
      WideCharToMultiByte(CP_UTF8, 0, wide, -1, nullptr, 0, nullptr, nullptr);
  if (needed <= 1) return "";
  std::string out(static_cast<size_t>(needed - 1), '\0');
  WideCharToMultiByte(CP_UTF8, 0, wide, -1, out.data(), needed - 1, nullptr,
                      nullptr);
  return out;
}

std::wstring GetSystemLocaleTag() {
  wchar_t buf[LOCALE_NAME_MAX_LENGTH] = {0};
  if (GetUserDefaultLocaleName(buf, LOCALE_NAME_MAX_LENGTH) > 0) {
    return std::wstring(buf);
  }
  return L"";
}

}  // namespace

SpellCheckChannel::SpellCheckChannel(flutter::BinaryMessenger* messenger) {
  channel_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      messenger, "rarounic/spell_check",
      &flutter::StandardMethodCodec::GetInstance());

  CoCreateInstance(__uuidof(SpellCheckerFactory), nullptr, CLSCTX_INPROC_SERVER,
                   IID_PPV_ARGS(&factory_));

  channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) { HandleMethodCall(call, std::move(result)); });
}

SpellCheckChannel::~SpellCheckChannel() {
  checkers_.clear();
  factory_.Reset();
}

Microsoft::WRL::ComPtr<ISpellChecker> SpellCheckChannel::GetCheckerForLocale(
    const std::string& locale_utf8) {
  if (!factory_) return nullptr;

  std::string normalized = locale_utf8;
  std::replace(normalized.begin(), normalized.end(), '_', '-');
  std::wstring requested = Utf8ToWide(normalized);

  std::vector<std::wstring> candidates;
  if (!requested.empty()) {
    candidates.push_back(requested);
    std::wstring lower = requested;
    std::transform(lower.begin(), lower.end(), lower.begin(), ::towlower);
    if (lower == L"de" || lower.rfind(L"de-", 0) == 0) {
      candidates.push_back(L"de-DE");
      candidates.push_back(L"de-AT");
      candidates.push_back(L"de-CH");
    } else if (lower == L"en" || lower.rfind(L"en-", 0) == 0) {
      candidates.push_back(L"en-US");
      candidates.push_back(L"en-GB");
    }
  }
  std::wstring sys_tag = GetSystemLocaleTag();
  if (!sys_tag.empty()) candidates.push_back(sys_tag);
  candidates.push_back(L"de-DE");
  candidates.push_back(L"en-US");

  for (const auto& tag : candidates) {
    auto it = checkers_.find(tag);
    if (it != checkers_.end()) {
      return it->second;
    }
    BOOL supported = FALSE;
    if (SUCCEEDED(factory_->IsSupported(tag.c_str(), &supported)) &&
        supported) {
      Microsoft::WRL::ComPtr<ISpellChecker> checker;
      if (SUCCEEDED(factory_->CreateSpellChecker(tag.c_str(), &checker)) &&
          checker) {
        checkers_[tag] = checker;
        return checker;
      }
    }
  }
  return nullptr;
}

void SpellCheckChannel::HandleMethodCall(
    const flutter::MethodCall<flutter::EncodableValue>& call,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
  if (call.method_name() != "checkText") {
    result->NotImplemented();
    return;
  }

  const auto* args = std::get_if<flutter::EncodableMap>(call.arguments());
  if (!args) {
    result->Success(flutter::EncodableList{});
    return;
  }

  std::string text_utf8;
  std::string locale_utf8;
  auto text_it = args->find(flutter::EncodableValue("text"));
  if (text_it != args->end()) {
    if (const auto* s = std::get_if<std::string>(&text_it->second)) {
      text_utf8 = *s;
    }
  }
  auto loc_it = args->find(flutter::EncodableValue("locale"));
  if (loc_it != args->end()) {
    if (const auto* s = std::get_if<std::string>(&loc_it->second)) {
      locale_utf8 = *s;
    }
  }

  if (text_utf8.empty()) {
    result->Success(flutter::EncodableList{});
    return;
  }

  auto checker = GetCheckerForLocale(locale_utf8);
  if (!checker) {
    result->Success(flutter::EncodableList{});
    return;
  }

  std::wstring wtext = Utf8ToWide(text_utf8);
  if (wtext.empty()) {
    result->Success(flutter::EncodableList{});
    return;
  }

  Microsoft::WRL::ComPtr<IEnumSpellingError> errors;
  if (FAILED(checker->Check(wtext.c_str(), &errors)) || !errors) {
    result->Success(flutter::EncodableList{});
    return;
  }

  flutter::EncodableList spans;
  Microsoft::WRL::ComPtr<ISpellingError> error;
  while (errors->Next(&error) == S_OK && error) {
    ULONG start = 0;
    ULONG length = 0;
    CORRECTIVE_ACTION action = CORRECTIVE_ACTION_NONE;
    error->get_StartIndex(&start);
    error->get_Length(&length);
    error->get_CorrectiveAction(&action);

    if (length > 0 && action != CORRECTIVE_ACTION_NONE &&
        static_cast<size_t>(start) + static_cast<size_t>(length) <=
            wtext.size()) {
      flutter::EncodableList suggestions;
      std::set<std::string> seen;

      if (action == CORRECTIVE_ACTION_REPLACE) {
        LPWSTR repl = nullptr;
        if (SUCCEEDED(error->get_Replacement(&repl)) && repl) {
          std::string s = WideToUtf8(repl);
          if (!s.empty() && seen.insert(s).second) {
            suggestions.push_back(flutter::EncodableValue(s));
          }
          CoTaskMemFree(repl);
        }
      }

      std::wstring word = wtext.substr(start, length);
      Microsoft::WRL::ComPtr<IEnumString> enum_sugg;
      if (SUCCEEDED(checker->Suggest(word.c_str(), &enum_sugg)) && enum_sugg) {
        LPOLESTR item = nullptr;
        ULONG fetched = 0;
        while (suggestions.size() < 5 &&
               enum_sugg->Next(1, &item, &fetched) == S_OK && fetched == 1) {
          if (item) {
            std::string s = WideToUtf8(item);
            if (!s.empty() && seen.insert(s).second) {
              suggestions.push_back(flutter::EncodableValue(s));
            }
            CoTaskMemFree(item);
          }
        }
      }

      flutter::EncodableMap entry;
      entry[flutter::EncodableValue("start")] =
          flutter::EncodableValue(static_cast<int32_t>(start));
      entry[flutter::EncodableValue("end")] =
          flutter::EncodableValue(static_cast<int32_t>(start + length));
      entry[flutter::EncodableValue("suggestions")] =
          flutter::EncodableValue(std::move(suggestions));
      spans.push_back(flutter::EncodableValue(std::move(entry)));
    }
    error.Reset();
  }

  result->Success(flutter::EncodableValue(std::move(spans)));
}
