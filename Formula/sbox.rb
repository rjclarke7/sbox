class Sbox < Formula
  desc "Isolated Linux sandboxes for autonomous CLI coding agents on Apple Silicon macOS"
  homepage "https://github.com/rjclarke7/sbox"
  url "https://github.com/rjclarke7/sbox/archive/refs/tags/v1.0.0.tar.gz"
  sha256 "REPLACE_WITH_V1_0_0_TARBALL_SHA256"
  license "MIT"
  head "https://github.com/rjclarke7/sbox.git", branch: "main"

  depends_on :macos
  depends_on arch: :arm64
  depends_on "lima"
  uses_from_macos "python"

  def install
    bin.install "skills/agent-sandbox-bootstrap/scripts/sbox"
    pkgshare.install "skills/agent-sandbox-bootstrap/assets"
    pkgshare.install "skills/agent-sandbox-bootstrap/references"
    (pkgshare/"scripts").install "skills/agent-sandbox-bootstrap/scripts/shell-hook.sh"
  end

  def caveats
    <<~EOS
      To finish setting up sbox:
        1. Configure your enabled agents and optional padlock terminal prompt:
           sbox install --agents claude,codex,agy
           # Or keep your shell dotfiles untouched:
           sbox install --agents claude,codex,agy --no-shell-hook

        2. Build the reusable base sandboxes once (~2-4 minutes):
           sbox update

        3. Sign in once inside the working base sandbox:
           sbox login

      To cleanly remove tracked VMs, local state, and shell hooks before uninstalling:
        sbox uninstall && brew uninstall sbox
    EOS
  end

  test do
    assert_match "sbox ", shell_output("#{bin}/sbox --version")
    script_out = shell_output("#{bin}/sbox export-script --print-script")
    assert_match "MIN_LIMA_VERSION", script_out
  end
end
