class Sbox < Formula
  desc "Isolated Linux VM sandboxes for desktop, IDE, and CLI coding agents"
  homepage "https://github.com/rjclarke7/sbox"
  url "https://github.com/rjclarke7/sbox/archive/refs/tags/v0.3.1.tar.gz"
  sha256 "REPLACE_WITH_RELEASE_TARBALL_SHA256"
  license "MIT"
  head "https://github.com/rjclarke7/sbox.git", branch: "main"

  depends_on arch: :arm64
  depends_on "lima"
  depends_on macos: :ventura

  def install
    libexec.install "skills/agent-sandbox-bootstrap/scripts/sbox"
    inreplace libexec/"sbox", "#!/usr/bin/env python3", "#!/usr/bin/python3"

    pkgshare.install "skills/agent-sandbox-bootstrap/assets"
    pkgshare.install "skills/agent-sandbox-bootstrap/menubar"
    pkgshare.install "skills/agent-sandbox-bootstrap/references"
    (pkgshare/"scripts").install "skills/agent-sandbox-bootstrap/scripts/shell-hook.sh"

    zsh_completion.install "skills/agent-sandbox-bootstrap/completions/_sbox"
    bash_completion.install "skills/agent-sandbox-bootstrap/completions/sbox.bash" => "sbox"

    (bin/"sbox").write_env_script(
      libexec/"sbox",
      AGENT_SANDBOX_SKILL_DIR: opt_pkgshare,
      SBOX_MANAGED_BY:         "homebrew",
    )
  end

  def caveats
    <<~EOS
      To finish setting up sbox:
        sbox setup

      sbox setup installs one lightweight Menu Bar helper (~15 MB RAM, ~0% idle CPU)
      to toggle global sandboxing, auto-wake the VM when Antigravity connects over SSH,
      and sleep the VM when idle. Pass --no-menubar to run CLI-only.

      To uninstall completely (removing VMs, SboxMenu.app, LaunchAgents, SSH config, and hooks):
        sbox uninstall && brew uninstall sbox
      Homebrew formulae cannot remove state or VMs outside Cellar during 'brew uninstall'.
      If you already ran 'brew uninstall sbox', run:
        ~/.local/state/agent-sandbox/runtime/scripts/sbox uninstall
      or click 'Uninstall sbox…' in the Menu Bar app.
    EOS
  end

  test do
    assert_match "sbox ", shell_output("#{bin}/sbox --version")
    assert_match "Usage:", shell_output("#{bin}/sbox --help")

    work_dir = testpath/"work"
    out_dir = testpath/"out"
    work_dir.mkpath
    out_dir.mkpath
    script_path = out_dir/"sbox-bootstrap.py"
    cd work_dir do
      system bin/"sbox", "export-script", "--out", script_path
    end
    assert_path_exists script_path
    system "/usr/bin/python3", "-m", "py_compile", script_path

    good_patch = testpath/"good.patch"
    good_patch.write <<~PATCH
      diff --git a/hello.txt b/hello.txt
      new file mode 100644
      index 0000000..ce01362
      --- /dev/null
      +++ b/hello.txt
      @@ -0,0 +1 @@
      +hello
    PATCH
    system bin/"sbox", "validate-patch", good_patch

    bad_patch = testpath/"bad.patch"
    bad_patch.write <<~PATCH
      diff --git a/link b/link
      new file mode 120000
      index 0000000..1234567
      --- /dev/null
      +++ b/link
      @@ -0,0 +1 @@
      +/etc/passwd
    PATCH
    assert_match "Unsafe patch rejected", shell_output("#{bin}/sbox validate-patch #{bad_patch} 2>&1", 1)
  end
end
