// The only translation unit that expands the official discordpp.h wrapper.
#define DISCORDPP_IMPLEMENTATION
#if __has_include(<discord_partner_sdk/discordpp.h>)
#include <discord_partner_sdk/discordpp.h>  // iOS XCFramework
#else
#include "discordpp.h"  // Android prefab module from the AAR
#endif

#include "agp_discord_core.h"

#include <utility>

namespace agp_discord {

struct Core::State {
  uint64_t application_id = 0;
  Events* events = nullptr;
  bool alive = true;
  std::shared_ptr<discordpp::Client> client;
};

namespace {

Outcome ToOutcome(const discordpp::ClientResult& result) {
  Outcome outcome;
  outcome.ok = result.Successful();
  if (outcome.ok) return outcome;
  outcome.type = static_cast<int32_t>(result.Type());
  outcome.http_status = static_cast<int32_t>(result.Status());
  outcome.error_code = result.ErrorCode();
  outcome.retryable = result.Retryable();
  outcome.retry_after = result.RetryAfter();
  // Error() is a short description. ResponseBody() is intentionally dropped.
  outcome.message = result.Error();
  if (outcome.message.size() > 200) outcome.message.resize(200);
  return outcome;
}

Outcome Failure(int32_t type, const char* message) {
  Outcome outcome;
  outcome.ok = false;
  outcome.type = type;
  outcome.message = message;
  return outcome;
}

constexpr int32_t kValidationError = 6;

}  // namespace

Core::Core(uint64_t application_id, Events* events) : state_(std::make_shared<State>()) {
  state_->application_id = application_id;
  state_->events = events;
  state_->client = std::make_shared<discordpp::Client>();
  state_->client->SetApplicationId(application_id);

  std::weak_ptr<State> weak = state_;
  state_->client->SetStatusChangedCallback(
      [weak](discordpp::Client::Status status, discordpp::Client::Error error, int32_t detail) {
        auto state = weak.lock();
        if (!state || !state->alive) return;
        state->events->OnStatus(static_cast<int32_t>(status), static_cast<int32_t>(error), detail);
      });
  state_->client->SetTokenExpirationCallback([weak]() {
    auto state = weak.lock();
    if (!state || !state->alive) return;
    state->events->OnTokenExpiring();
  });
}

Core::~Core() {
  state_->alive = false;
  // Destroying the Client closes its connection; any callbacks that run while
  // it shuts down see alive == false and are ignored.
  state_->client.reset();
}

void Core::Authorize(int64_t request) {
  auto client = state_->client;
  auto verifier = client->CreateAuthorizationCodeVerifier();
  discordpp::AuthorizationArgs args{};
  args.SetClientId(state_->application_id);
  args.SetScopes(discordpp::Client::GetDefaultPresenceScopes());
  args.SetCodeChallenge(verifier.Challenge());

  std::weak_ptr<State> weak = state_;
  client->Authorize(args, [weak, request, verifier](discordpp::ClientResult result,
                                                     std::string code,
                                                     std::string redirect_uri) {
    auto state = weak.lock();
    if (!state || !state->alive) return;
    if (!result.Successful()) {
      state->events->OnTokens(request, ToOutcome(result), Tokens{});
      return;
    }
    state->client->GetToken(
        state->application_id, code, verifier.Verifier(), redirect_uri,
        [weak, request](discordpp::ClientResult result, std::string access_token,
                        std::string refresh_token, discordpp::AuthorizationTokenType,
                        int32_t expires_in, std::string scope) {
          auto state = weak.lock();
          if (!state || !state->alive) return;
          Tokens tokens;
          if (result.Successful()) {
            tokens.access_token = std::move(access_token);
            tokens.refresh_token = std::move(refresh_token);
            tokens.scope = std::move(scope);
            tokens.expires_in = expires_in;
          }
          state->events->OnTokens(request, ToOutcome(result), tokens);
        });
  });
}

void Core::AbortAuthorize() { state_->client->AbortAuthorize(); }

void Core::RefreshToken(int64_t request, const std::string& refresh_token) {
  if (refresh_token.empty()) {
    state_->events->OnTokens(request, Failure(kValidationError, "missing refresh token"), Tokens{});
    return;
  }
  std::weak_ptr<State> weak = state_;
  state_->client->RefreshToken(
      state_->application_id, refresh_token,
      [weak, request](discordpp::ClientResult result, std::string access_token,
                      std::string refresh_token, discordpp::AuthorizationTokenType,
                      int32_t expires_in, std::string scope) {
        auto state = weak.lock();
        if (!state || !state->alive) return;
        Tokens tokens;
        if (result.Successful()) {
          tokens.access_token = std::move(access_token);
          tokens.refresh_token = std::move(refresh_token);
          tokens.scope = std::move(scope);
          tokens.expires_in = expires_in;
        }
        state->events->OnTokens(request, ToOutcome(result), tokens);
      });
}

void Core::FetchCurrentUser(int64_t request, const std::string& access_token) {
  std::weak_ptr<State> weak = state_;
  state_->client->FetchCurrentUser(
      discordpp::AuthorizationTokenType::Bearer, access_token,
      [weak, request](discordpp::ClientResult result, uint64_t id, std::string name) {
        auto state = weak.lock();
        if (!state || !state->alive) return;
        state->events->OnUser(request, ToOutcome(result),
                              result.Successful() ? std::to_string(id) : std::string(),
                              result.Successful() ? name : std::string());
      });
}

void Core::Connect(int64_t request, const std::string& access_token) {
  std::weak_ptr<State> weak = state_;
  state_->client->UpdateToken(discordpp::AuthorizationTokenType::Bearer, access_token,
                              [weak, request](discordpp::ClientResult result) {
                                auto state = weak.lock();
                                if (!state || !state->alive) return;
                                if (result.Successful()) {
                                  // Connect() also covers Disconnecting: the SDK waits
                                  // for the disconnect to finish, then reconnects. A
                                  // live connection just picks up the new token.
                                  auto status = state->client->GetStatus();
                                  if (status == discordpp::Client::Status::Disconnected ||
                                      status == discordpp::Client::Status::Disconnecting) {
                                    state->client->Connect();
                                  }
                                }
                                state->events->OnDone(request, ToOutcome(result));
                              });
}

void Core::Disconnect() { state_->client->Disconnect(); }

void Core::RevokeToken(int64_t request, const std::string& token) {
  std::weak_ptr<State> weak = state_;
  state_->client->RevokeToken(state_->application_id, token,
                              [weak, request](discordpp::ClientResult result) {
                                auto state = weak.lock();
                                if (!state || !state->alive) return;
                                state->events->OnDone(request, ToOutcome(result));
                              });
}

void Core::UpdatePresence(int64_t request, const Presence& presence) {
  discordpp::Activity activity{};
  activity.SetType(static_cast<discordpp::ActivityTypes>(presence.type));
  if (!presence.name.empty()) activity.SetName(presence.name);
  if (!presence.details.empty()) activity.SetDetails(presence.details);
  if (!presence.state.empty()) activity.SetState(presence.state);
  if (presence.start_ms != 0 || presence.end_ms != 0) {
    discordpp::ActivityTimestamps timestamps{};
    if (presence.start_ms != 0) timestamps.SetStart(presence.start_ms);
    if (presence.end_ms != 0) timestamps.SetEnd(presence.end_ms);
    activity.SetTimestamps(timestamps);
  }
  if (!presence.large_image.empty()) {
    discordpp::ActivityAssets assets{};
    assets.SetLargeImage(presence.large_image);
    if (!presence.large_text.empty()) assets.SetLargeText(presence.large_text);
    activity.SetAssets(assets);
  }
  std::weak_ptr<State> weak = state_;
  state_->client->UpdateRichPresence(std::move(activity),
                                     [weak, request](discordpp::ClientResult result) {
                                       auto state = weak.lock();
                                       if (!state || !state->alive) return;
                                       state->events->OnDone(request, ToOutcome(result));
                                     });
}

void Core::ClearPresence() { state_->client->ClearRichPresence(); }

void Core::RunCallbacks() { discordpp::RunCallbacks(); }

std::string Core::Version() {
  return std::to_string(discordpp::Client::GetVersionMajor()) + "." +
         std::to_string(discordpp::Client::GetVersionMinor()) + "." +
         std::to_string(discordpp::Client::GetVersionPatch());
}

}  // namespace agp_discord
