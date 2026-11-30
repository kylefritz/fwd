class Fwd < Formula
  desc "SSH port forwarding for the macOS menu bar"
  homepage "https://github.com/kylefritz/fwd"
  url "https://github.com/kylefritz/fwd/releases/download/v0.1.0/fwd.zip"
  version "0.1.0"
  sha256 "0000000000000000000000000000000000000000000000000000000000000000"
  license "MIT"

  depends_on arch: :arm64
  depends_on macos: :tahoe

  def install
    # The app the release workflow built, signed with a Developer ID and
    # notarized by Apple. It used to be built here with `swift build`, which
    # failed on any Mac whose Command Line Tools were broken or out of date
    # (kylefritz/homebrew-tap#1). Homebrew's downloads aren't quarantined.
    #
    # Homebrew steps into an archive's only top-level folder, and here that
    # is fwd.app itself, so the app's Contents is what's in front of us.
    if File.directory?("Contents")
      (prefix/"fwd.app").install "Contents"
    else
      prefix.install "fwd.app"
    end
    bin.install_symlink prefix/"fwd.app/Contents/Resources/bin/fwd"
  end

  def caveats
    <<~EOS
      Start fwd from a terminal with:
        fwd open
      It lives in the menu bar. `fwd` alone lists the commands. Ports are kept in ~/.config/fwd/ports.yaml.
    EOS
  end

  test do
    assert_equal version.to_s, shell_output("#{bin}/fwd --version").strip
  end
end
