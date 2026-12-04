#
# iOS side of the Discord Social SDK plugin.
#
# discord_partner_sdk.xcframework is proprietary and not in git:
# tool/discord_social_sdk.py installs the pinned release build into
# Frameworks/. `pod install` stops with a clear error when it is missing, so a
# build can never silently ship without Discord support.
#
require 'json'

sdk_lock = JSON.parse(File.read(File.join(File.dirname(__FILE__), '..', 'sdk.lock.json')))
sdk_version = sdk_lock['version']
frameworks = File.join(File.dirname(__FILE__), 'Frameworks')
stamp = File.join(frameworks, 'sdk-version.txt')
installed = File.exist?(stamp) && File.read(stamp).strip == sdk_version &&
            File.directory?(File.join(frameworks, 'discord_partner_sdk.xcframework'))
unless installed
  raise "Discord Social SDK #{sdk_version} for iOS is not installed (#{frameworks}). " \
        'Install it with `python3 tool/discord_social_sdk.py install --platform ios` ' \
        'from flutter_app/ (see docs/discord-social-sdk.md).'
end

Pod::Spec.new do |s|
  s.name             = 'discord_social_sdk'
  s.version          = '1.0.0'
  s.summary          = 'Official Discord Social SDK bindings (account linking, Rich Presence).'
  s.description      = <<-DESC
Flutter bindings for the official Discord Social SDK: OAuth2 account linking
through the Discord app or the system browser, and Rich Presence updates.
                       DESC
  s.homepage         = 'https://github.com/AvianJay/aniGamerPlus'
  s.license          = { :type => 'GPL-3.0' }
  s.author           = { 'aniGamerPlus' => 'noreply@github.com' }
  s.source           = { :path => '.' }
  # The C++ core lives in ../src and is shared with Android; see the forwarder.
  s.source_files     = 'Classes/**/*.{h,m,mm,cpp}'
  s.public_header_files = 'Classes/DiscordSocialSdkPlugin.h'
  s.dependency 'Flutter'
  # The Social SDK officially supports iOS 15.1+; its binary itself targets
  # iOS 11, so the app keeps its iOS 15.0 deployment target.
  s.platform = :ios, '15.0'
  s.vendored_frameworks = 'Frameworks/discord_partner_sdk.xcframework'
  s.resource_bundles = { 'discord_social_sdk_notices' => ['Frameworks/License-Notices.txt'] }
  s.frameworks = 'AuthenticationServices', 'SafariServices'
  s.library = 'c++'
  s.pod_target_xcconfig = {
    'DEFINES_MODULE' => 'YES',
    'CLANG_CXX_LANGUAGE_STANDARD' => 'c++20',
    'CLANG_CXX_LIBRARY' => 'libc++',
    # CocoaPods copies the right XCFramework slice into
    # PODS_XCFRAMEWORKS_BUILD_DIR and adds it to FRAMEWORK_SEARCH_PATHS, but
    # does not link a *dynamic* vendored XCFramework into a pod that has its
    # own sources, so the bridge's Discord_* C calls were undefined.
    'OTHER_LDFLAGS' => '$(inherited) -framework "discord_partner_sdk"',
    # The XCFramework only has arm64 slices (device and Apple-silicon simulator).
    'EXCLUDED_ARCHS[sdk=iphonesimulator*]' => 'i386 x86_64',
  }
end
