cask "acu" do
  version "0.1.13"
  sha256 "f501005d00c119423ee3e2a7af7137c1b773309c2b53d59023b61b6d33ae8c19"

  url "https://github.com/rectcircle/acu/releases/download/v#{version}/ACU-0.1.13-macos-universal.tar.gz"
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
