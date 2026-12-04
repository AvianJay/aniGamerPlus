// Presence-only bridge over the official Discord Social SDK C++ API.
//
// Shared by the Android (JNI) and iOS (Objective-C++) plugin glue. Only plain
// standard types cross this header, so the large discordpp.h is compiled in a
// single translation unit (agp_discord_core.cpp).
//
// Threading: every method, and Core::RunCallbacks, must be called from the same
// thread. All SDK callbacks are delivered from inside RunCallbacks, so Events
// methods run on that thread too.
#pragma once

#include <cstdint>
#include <memory>
#include <string>

namespace agp_discord {

// Mirrors discordpp::ClientResult without exposing it. `message` is the SDK's
// short error description; it never contains tokens and is not logged here.
struct Outcome {
  bool ok = true;
  int32_t type = 0;  // discordpp::ErrorType
  int32_t http_status = 0;
  int32_t error_code = 0;
  bool retryable = false;
  float retry_after = 0;
  std::string message;
};

struct Tokens {
  std::string access_token;
  std::string refresh_token;
  std::string scope;
  int32_t expires_in = 0;  // seconds
};

struct Presence {
  int32_t type = 3;  // discordpp::ActivityTypes::Watching
  std::string name;
  std::string details;
  std::string state;
  std::string large_image;
  std::string large_text;
  uint64_t start_ms = 0;
  uint64_t end_ms = 0;
};

class Events {
 public:
  virtual ~Events() = default;
  virtual void OnStatus(int32_t status, int32_t error, int32_t detail) = 0;
  virtual void OnTokenExpiring() = 0;
  virtual void OnTokens(int64_t request, const Outcome& outcome, const Tokens& tokens) = 0;
  virtual void OnUser(int64_t request,
                      const Outcome& outcome,
                      const std::string& id,
                      const std::string& name) = 0;
  virtual void OnDone(int64_t request, const Outcome& outcome) = 0;
};

class Core {
 public:
  // `events` must outlive the Core.
  Core(uint64_t application_id, Events* events);
  ~Core();
  Core(const Core&) = delete;
  Core& operator=(const Core&) = delete;

  // Client::Authorize with PKCE and the default presence scopes, followed by
  // Client::GetToken. Reports through Events::OnTokens.
  void Authorize(int64_t request);
  void AbortAuthorize();
  void RefreshToken(int64_t request, const std::string& refresh_token);
  void FetchCurrentUser(int64_t request, const std::string& access_token);
  // Client::UpdateToken followed by Client::Connect. Reports via OnDone once
  // the token is accepted; connection progress arrives through OnStatus.
  void Connect(int64_t request, const std::string& access_token);
  void Disconnect();
  void RevokeToken(int64_t request, const std::string& token);
  void UpdatePresence(int64_t request, const Presence& presence);
  void ClearPresence();

  static void RunCallbacks();
  static std::string Version();

 private:
  struct State;
  std::shared_ptr<State> state_;
};

}  // namespace agp_discord
