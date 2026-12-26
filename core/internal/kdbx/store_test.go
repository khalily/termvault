package kdbx

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/tobischo/gokeepasslib/v3"
)

func createTestKDBX4(t *testing.T, path, password string) {
	t.Helper()
	db := gokeepasslib.NewDatabase(gokeepasslib.WithDatabaseKDBXVersion40())
	db.Credentials = gokeepasslib.NewPasswordCredentials(password)
	db.Content.Meta.DatabaseName = "TerminalTest"
	db.Content.Meta.RecycleBinEnabled.Bool = true

	root := gokeepasslib.NewGroup()
	root.Name = "Root"

	// Terminal password entry with TOTP + AutoType + custom unknown attribute
	pwEntry := gokeepasslib.NewEntry()
	pwEntry.Tags = "jump;prod"
	pwEntry.Values = []gokeepasslib.ValueData{
		{Key: "Title", Value: gokeepasslib.V{Content: "bastion.example.com"}},
		{Key: "UserName", Value: gokeepasslib.V{Content: "alice"}},
		{Key: "Password", Value: gokeepasslib.V{Content: "s3cr3t!P@ss", Protected: newBool(true)}},
		{Key: "URL", Value: gokeepasslib.V{Content: "ssh://bastion.example.com"}},
		{Key: "Notes", Value: gokeepasslib.V{Content: "bastion host"}},
		{Key: "otp", Value: gokeepasslib.V{Content: "otpauth://totp/jump:alice?secret=JBSWY3DPEHPK3PXP&algorithm=SHA1&digits=6&period=30", Protected: newBool(true)}},
		{Key: "CustomKeep", Value: gokeepasslib.V{Content: "preserve-me"}},
	}
	pwEntry.AutoType.Enabled.Bool = true
	pwEntry.AutoType.DefaultSequence = "{PASSWORD}{ENTER}{DELAY 1500}{TOTP}{ENTER}"

	// SSH key entry with binary attachment + KeeAgent.settings
	sshEntry := gokeepasslib.NewEntry()
	sshEntry.Tags = "ecs;ssh"
	sshEntry.Values = []gokeepasslib.ValueData{
		{Key: "Title", Value: gokeepasslib.V{Content: "ecs-prod"}},
		{Key: "UserName", Value: gokeepasslib.V{Content: "root"}},
		{Key: "Password", Value: gokeepasslib.V{Content: "", Protected: newBool(true)}},
		{Key: "URL", Value: gokeepasslib.V{Content: "ssh://ecs"}},
	}
	fakeKey := []byte("-----BEGIN OPENSSH PRIVATE KEY-----\nfake-test-key-body\n-----END OPENSSH PRIVATE KEY-----\n")
	keyBin := db.AddBinary(fakeKey)
	settings := NewDefaultKeeAgentSettings("id_ed25519_ecs")
	settings.UseConfirmConstraintWhenAdding = true
	settingsXML, err := settings.MarshalXMLBytes()
	if err != nil {
		t.Fatalf("marshal KeeAgent.settings: %v", err)
	}
	settingsBin := db.AddBinary(settingsXML)
	sshEntry.Binaries = append(sshEntry.Binaries,
		gokeepasslib.NewBinaryReference("id_ed25519_ecs", keyBin.ID),
		gokeepasslib.NewBinaryReference(KeeAgentSettingsAttachmentName, settingsBin.ID),
	)

	root.Entries = []gokeepasslib.Entry{pwEntry, sshEntry}
	db.Content.Root = &gokeepasslib.RootData{Groups: []gokeepasslib.Group{root}}

	if err := db.LockProtectedEntries(); err != nil {
		t.Fatalf("lock entries: %v", err)
	}
	f, err := os.OpenFile(path, os.O_CREATE|os.O_TRUNC|os.O_WRONLY, 0o600)
	if err != nil {
		t.Fatalf("open file: %v", err)
	}
	defer f.Close()
	if err := gokeepasslib.NewEncoder(f).Encode(db); err != nil {
		t.Fatalf("encode db: %v", err)
	}
}

func TestVaultStoreZeroMigrationReadAndRoundTrip(t *testing.T) {
	dir := t.TempDir()
	dbPath := filepath.Join(dir, "terminal.kdbx")
	createTestKDBX4(t, dbPath, "master-pass-123")

	store := NewVaultStore()
	if err := store.Open(dbPath, "master-pass-123", ""); err != nil {
		t.Fatalf("Open failed: %v", err)
	}

	entries, err := store.ListEntries(false)
	if err != nil {
		t.Fatalf("ListEntries failed: %v", err)
	}
	if len(entries) != 2 {
		t.Fatalf("expected 2 entries, got %d", len(entries))
	}

	var pwSummary, sshSummary EntrySummary
	for _, e := range entries {
		switch e.Title {
		case "bastion.example.com":
			pwSummary = e
		case "ecs-prod":
			sshSummary = e
		}
	}
	if pwSummary.Kind != EntryKindPassword || !pwSummary.HasTOTP {
		t.Fatalf("unexpected pw entry summary: %+v", pwSummary)
	}
	if sshSummary.Kind != EntryKindSSHKey || !sshSummary.SSHAddAtOpen || !sshSummary.SSHRemoveAtClose || !sshSummary.SSHConfirm {
		t.Fatalf("unexpected ssh entry summary: %+v", sshSummary)
	}

	// Read password secret and verify TOTP calculation
	pwSec, err := store.GetEntrySecret(pwSummary.UUID, time.Unix(59, 0))
	if err != nil {
		t.Fatalf("GetEntrySecret(pw) failed: %v", err)
	}
	if pwSec.Password != "s3cr3t!P@ss" {
		t.Fatalf("password mismatch: %q", pwSec.Password)
	}
	if pwSec.AutoTypeSequence != "{PASSWORD}{ENTER}{DELAY 1500}{TOTP}{ENTER}" {
		t.Fatalf("autotype sequence mismatch: %q", pwSec.AutoTypeSequence)
	}
	if pwSec.TOTP == nil || len(pwSec.TOTP.Value) != 6 {
		t.Fatalf("expected 6-digit TOTP, got %+v", pwSec.TOTP)
	}

	// Update password entry -> old version must be saved into History, CustomKeep preserved
	updated, err := store.UpsertPasswordEntry(UpsertPasswordInput{
		UUID:             pwSummary.UUID,
		Title:            "bastion.example.com",
		Username:         "alice",
		Password:         "n3w-S3cr3t!",
		URL:              "ssh://bastion.example.com",
		Notes:            "updated bastion",
		Tags:             []string{"jump", "prod"},
		TOTPURI:          "otpauth://totp/jump:alice?secret=JBSWY3DPEHPK3PXP&algorithm=SHA1&digits=6&period=30",
		AutoTypeSequence: "{PASSWORD}{TOTP}{ENTER}",
		Favorite:         true,
	})
	if err != nil {
		t.Fatalf("UpsertPasswordEntry failed: %v", err)
	}
	if !updated.Favorite {
		t.Fatalf("expected favorite=true after update")
	}

	// Verify backup file (.old.kdbx) created and permissions are 0600 on SaveAtomic
	if err := store.SaveAtomic(dbPath); err != nil {
		t.Fatalf("SaveAtomic failed: %v", err)
	}
	oldPath := filepath.Join(dir, "terminal.old.kdbx")
	info, err := os.Stat(oldPath)
	if err != nil {
		t.Fatalf("expected backup %s to exist: %v", oldPath, err)
	}
	if info.Mode().Perm() != 0o600 {
		t.Fatalf("expected backup perm 0600, got %o", info.Mode().Perm())
	}
	dbInfo, err := os.Stat(dbPath)
	if err != nil {
		t.Fatalf("stat saved db: %v", err)
	}
	if dbInfo.Mode().Perm() != 0o600 {
		t.Fatalf("expected db perm 0600, got %o", dbInfo.Mode().Perm())
	}

	// Re-open with a fresh store and confirm History + CustomKeep + SSH attachment survived
	store2 := NewVaultStore()
	if err := store2.Open(dbPath, "master-pass-123", ""); err != nil {
		t.Fatalf("re-open failed: %v", err)
	}
	pwSec2, err := store2.GetEntrySecret(pwSummary.UUID, time.Unix(59, 0))
	if err != nil {
		t.Fatalf("re-read pw secret: %v", err)
	}
	if pwSec2.Password != "n3w-S3cr3t!" {
		t.Fatalf("expected updated password, got %q", pwSec2.Password)
	}
	if pwSec2.CustomFields["CustomKeep"] != "preserve-me" {
		t.Fatalf("custom field CustomKeep lost: %+v", pwSec2.CustomFields)
	}
	if pwSec2.HistoryCount != 1 {
		t.Fatalf("expected HistoryCount=1, got %d", pwSec2.HistoryCount)
	}
	sshSec2, err := store2.GetSSHKeyMaterial(sshSummary.UUID)
	if err != nil {
		t.Fatalf("re-read ssh key material: %v", err)
	}
	if !strings.Contains(string(sshSec2.PrivateKey), "fake-test-key-body") {
		t.Fatalf("ssh private key attachment corrupted")
	}

	// Delete (move to recycle bin) & restore
	if err := store2.DeleteEntry(pwSummary.UUID); err != nil {
		t.Fatalf("DeleteEntry failed: %v", err)
	}
	active, _ := store2.ListEntries(false)
	if len(active) != 1 {
		t.Fatalf("expected 1 active entry after delete, got %d", len(active))
	}
	all, _ := store2.ListEntries(true)
	if len(all) != 2 {
		t.Fatalf("expected 2 entries including recycle bin, got %d", len(all))
	}
	if err := store2.RestoreEntry(pwSummary.UUID); err != nil {
		t.Fatalf("RestoreEntry failed: %v", err)
	}
	activeAfter, _ := store2.ListEntries(false)
	if len(activeAfter) != 2 {
		t.Fatalf("expected 2 active entries after restore, got %d", len(activeAfter))
	}

	// Lock clears state
	store2.Lock()
	if store2.IsUnlocked() {
		t.Fatalf("expected store to be locked after Lock()")
	}
	if _, err := store2.ListEntries(false); err == nil {
		t.Fatalf("expected error listing entries while locked")
	}
}

func TestVaultStoreWrongPasswordRejected(t *testing.T) {
	dir := t.TempDir()
	dbPath := filepath.Join(dir, "terminal.kdbx")
	createTestKDBX4(t, dbPath, "correct-password")

	store := NewVaultStore()
	if err := store.Open(dbPath, "wrong-password", ""); err == nil {
		t.Fatalf("expected error opening with wrong password")
	}
	if store.IsUnlocked() {
		t.Fatalf("store must stay locked after failed Open")
	}
}

func TestVaultStoreBackupSnapshot(t *testing.T) {
	dir := t.TempDir()
	dbPath := filepath.Join(dir, "terminal.kdbx")
	createTestKDBX4(t, dbPath, "pw")

	store := NewVaultStore()
	if err := store.Open(dbPath, "pw", ""); err != nil {
		t.Fatalf("Open failed: %v", err)
	}
	snapPath := filepath.Join(dir, "Backups", "terminal-test.kdbx")
	if err := store.BackupSnapshot(snapPath); err != nil {
		t.Fatalf("BackupSnapshot failed: %v", err)
	}
	info, err := os.Stat(snapPath)
	if err != nil {
		t.Fatalf("snapshot missing: %v", err)
	}
	if info.Mode().Perm() != 0o600 {
		t.Fatalf("expected 0600 snapshot perm, got %o", info.Mode().Perm())
	}
}

func TestVaultStoreCreateAndReopen(t *testing.T) {
	dir := t.TempDir()
	dbPath := filepath.Join(dir, "nested", "terminal.kdbx")

	store := NewVaultStore()
	if err := store.Create(dbPath, "new-master-pass", "", "MyTermVault"); err != nil {
		t.Fatalf("Create failed: %v", err)
	}
	if !store.IsUnlocked() {
		t.Fatalf("expected store to be unlocked after Create")
	}
	if store.DatabaseName() != "MyTermVault" {
		t.Fatalf("expected database name MyTermVault, got %q", store.DatabaseName())
	}
	info, err := os.Stat(dbPath)
	if err != nil {
		t.Fatalf("created vault missing: %v", err)
	}
	if info.Mode().Perm() != 0o600 {
		t.Fatalf("expected 0600 vault perm, got %o", info.Mode().Perm())
	}

	sum, err := store.UpsertPasswordEntry(UpsertPasswordInput{
		Title:    "bastion.example.com",
		Username: "alice",
		Password: "synthetic-password",
	})
	if err != nil {
		t.Fatalf("UpsertPasswordEntry failed: %v", err)
	}
	if err := store.SaveAtomic(""); err != nil {
		t.Fatalf("SaveAtomic failed: %v", err)
	}
	store.Lock()

	reopened := NewVaultStore()
	if err := reopened.Open(dbPath, "new-master-pass", ""); err != nil {
		t.Fatalf("Open after Create failed: %v", err)
	}
	entries, err := reopened.ListEntries(false)
	if err != nil {
		t.Fatalf("ListEntries failed: %v", err)
	}
	if len(entries) != 1 || entries[0].UUID != sum.UUID {
		t.Fatalf("expected persisted entry %s, got %+v", sum.UUID, entries)
	}
}

func TestVaultStoreCreateRefusesOverwrite(t *testing.T) {
	dir := t.TempDir()
	dbPath := filepath.Join(dir, "existing.kdbx")
	sentinel := []byte("original-content")
	if err := os.WriteFile(dbPath, sentinel, 0o600); err != nil {
		t.Fatalf("write sentinel: %v", err)
	}

	store := NewVaultStore()
	err := store.Create(dbPath, "pw", "", "Overwrite")
	if err == nil {
		t.Fatalf("expected Create to refuse overwriting existing file")
	}
	if !strings.Contains(err.Error(), "already exists") {
		t.Fatalf("expected already exists error, got %v", err)
	}
	got, readErr := os.ReadFile(dbPath)
	if readErr != nil {
		t.Fatalf("read sentinel: %v", readErr)
	}
	if string(got) != string(sentinel) {
		t.Fatalf("existing file was modified")
	}

	// Dangling symlink must also be refused without creating the link target.
	linkPath := filepath.Join(dir, "dangling.kdbx")
	targetPath := filepath.Join(dir, "never-created.kdbx")
	if err := os.Symlink(targetPath, linkPath); err != nil {
		t.Fatalf("create dangling symlink: %v", err)
	}
	if err := store.Create(linkPath, "pw", "", "Symlink"); err == nil {
		t.Fatalf("expected Create to refuse dangling symlink")
	}
	if _, err := os.Lstat(targetPath); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("symlink target should not have been created, got err=%v", err)
	}
}

func TestVaultStoreCreateWithKeyFile(t *testing.T) {
	dir := t.TempDir()
	dbPath := filepath.Join(dir, "with-key.kdbx")
	keyPath := filepath.Join(dir, "test.keyx")
	if err := os.WriteFile(keyPath, []byte("synthetic-keyfile-material-32bytes!!"), 0o600); err != nil {
		t.Fatalf("write key file: %v", err)
	}

	store := NewVaultStore()
	if err := store.Create(dbPath, "pw-plus-key", keyPath, ""); err != nil {
		t.Fatalf("Create with key file failed: %v", err)
	}
	if store.DatabaseName() != "TermVault" {
		t.Fatalf("expected default database name TermVault, got %q", store.DatabaseName())
	}
	store.Lock()

	withoutKey := NewVaultStore()
	if err := withoutKey.Open(dbPath, "pw-plus-key", ""); err == nil {
		t.Fatalf("expected Open without key file to fail")
	}

	withKey := NewVaultStore()
	if err := withKey.Open(dbPath, "pw-plus-key", keyPath); err != nil {
		t.Fatalf("expected Open with key file to succeed: %v", err)
	}
}

func TestVaultStoreCreateValidatesInput(t *testing.T) {
	store := NewVaultStore()
	if err := store.Create("", "pw", "", "Demo"); err == nil {
		t.Fatalf("expected error on empty path")
	}
	dir := t.TempDir()
	if err := store.Create(filepath.Join(dir, "empty-creds.kdbx"), "", "", "Demo"); err == nil {
		t.Fatalf("expected error on empty password and keyfile")
	}
}
