cask "acu" do
  version "0.1.14"
  sha256 "8b6fe2b5890eb8fc2d4ea58b94bc5c5adcf679870ff6c8b36751bb1bbb116a5e"

  url "https://github.com/rectcircle/acu/releases/download/v#{version}/ACU-0.1.14-macos-universal.tar.gz"
  name "ACU"
  desc "Keep automation sessions active and protected"
  homepage "https://github.com/rectcircle/acu"

  depends_on macos: :sequoia

  app "ACU.app"

  zap trash: "~/Library/Preferences/github.com.rectcircle.acu.plist"

  caveats <<~EOS
    ACU is ad-hoc signed and is not notarized by Apple. If you trust this tap
    and its release artifacts, remove quarantine after installation with:
      /usr/bin/xattr -dr com.apple.quarantine /Applications/ACU.app
  EOS
end
