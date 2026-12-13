package linux

import "testing"

func TestCatalogKeyUsesLocale(t *testing.T) {
	t.Cleanup(setLocaleOverride("zh_CN.UTF-8"))
	if got := T("linux.cli.init_loaded"); got != "已加载现有 Fedora Ed25519 身份密钥。" {
		t.Fatalf("zh catalog = %q", got)
	}
	t.Cleanup(setLocaleOverride("en_US.UTF-8"))
	if got := T("linux.cli.init_loaded"); got != "Loaded the existing Fedora Ed25519 identity key." {
		t.Fatalf("en catalog = %q", got)
	}
}

func TestLocaleOverrideSelectsChineseOnlyWhenTagContainsZh(t *testing.T) {
	t.Cleanup(setLocaleOverride("ZH_CN.UTF-8"))
	if !useChinese() {
		t.Fatal("uppercase ZH locale should use Chinese")
	}

	t.Cleanup(setLocaleOverride("en_US.UTF-8"))
	if useChinese() {
		t.Fatal("English locale should stay English")
	}

	t.Cleanup(setLocaleOverride("C"))
	if useChinese() {
		t.Fatal("POSIX C locale should stay English")
	}
}

func TestLocaleEnvPriority(t *testing.T) {
	t.Cleanup(clearLocaleForce())

	t.Setenv("LC_ALL", "en_US.UTF-8")
	t.Setenv("LC_MESSAGES", "zh_CN.UTF-8")
	t.Setenv("LANG", "zh_CN.UTF-8")
	if useChinese() {
		t.Fatal("LC_ALL=en_US should select English even when LC_MESSAGES and LANG are Chinese")
	}

	t.Setenv("LC_ALL", "")
	t.Setenv("LC_MESSAGES", "zh_TW.UTF-8")
	t.Setenv("LANG", "C")
	if !useChinese() {
		t.Fatal("LC_MESSAGES containing zh should select Chinese when LC_ALL is empty")
	}

	t.Setenv("LC_MESSAGES", "")
	t.Setenv("LANG", "zh_HK.UTF-8")
	if !useChinese() {
		t.Fatal("LANG containing zh should select Chinese when higher-priority variables are empty")
	}

	t.Setenv("LANG", "C")
	if useChinese() {
		t.Fatal("non-Chinese locale should stay English")
	}
}

func TestLocaleOverrideBeatsEnvironment(t *testing.T) {
	t.Setenv("LC_ALL", "zh_CN.UTF-8")
	t.Cleanup(setLocaleOverride("en_GB.UTF-8"))
	if useChinese() {
		t.Fatal("injected locale should win over LC_ALL")
	}
}
