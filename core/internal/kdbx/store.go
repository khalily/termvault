package kdbx

import (
	"bytes"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/tobischo/gokeepasslib/v3"
	w "github.com/tobischo/gokeepasslib/v3/wrappers"

	"github.com/khalily/termvault/core/internal/mem"
	"github.com/khalily/termvault/core/internal/totp"
)

const (
	EntryKindPassword = "terminal_password"
	EntryKindSSHKey   = "ssh_key"

	FavoriteTag = "favorite"
)

var (
	ErrLocked          = errors.New("vault is locked")
	ErrEntryNotFound   = errors.New("entry not found")
	ErrInvalidArgument = errors.New("invalid argument")
)

func newBool(v bool) w.BoolWrapper {
	return w.NewBoolWrapper(v)
}

func formatUUID(u gokeepasslib.UUID) string {
	return hex.EncodeToString(u[:])
}

func parseUUID(s string) (gokeepasslib.UUID, error) {
	var u gokeepasslib.UUID
	clean := strings.TrimSpace(strings.ReplaceAll(s, "-", ""))
	raw, err := hex.DecodeString(clean)
	if err != nil || len(raw) != 16 {
		return u, fmt.Errorf("invalid UUID %q", s)
	}
	copy(u[:], raw)
	return u, nil
}

func splitTags(raw string) []string {
	if strings.TrimSpace(raw) == "" {
		return nil
	}
	replacer := strings.NewReplacer(",", ";", " ", ";")
	parts := strings.Split(replacer.Replace(raw), ";")
	out := make([]string, 0, len(parts))
	seen := make(map[string]struct{}, len(parts))
	for _, p := range parts {
		t := strings.TrimSpace(p)
		if t == "" {
			continue
		}
		key := strings.ToLower(t)
		if _, ok := seen[key]; ok {
			continue
		}
		seen[key] = struct{}{}
		out = append(out, t)
	}
	return out
}

func joinTags(tags []string, favorite bool) string {
	out := make([]string, 0, len(tags)+1)
	seen := make(map[string]struct{}, len(tags)+1)
	for _, t := range tags {
		c := strings.TrimSpace(t)
		if c == "" {
			continue
		}
		key := strings.ToLower(c)
		if key == FavoriteTag {
			continue
		}
		if _, ok := seen[key]; ok {
			continue
		}
		seen[key] = struct{}{}
		out = append(out, c)
	}
	if favorite {
		out = append(out, FavoriteTag)
	}
	return strings.Join(out, ";")
}

func hasTag(raw, target string) bool {
	for _, t := range splitTags(raw) {
		if strings.EqualFold(t, target) {
			return true
		}
	}
	return false
}

// EntrySummary is a non-sensitive overview safe for lists and HUD display.
type EntrySummary struct {
	UUID             string    `json:"uuid"`
	Kind             string    `json:"kind"`
	Title            string    `json:"title"`
	Username         string    `json:"username"`
	URL              string    `json:"url"`
	Tags             []string  `json:"tags"`
	GroupName        string    `json:"groupName"`
	Favorite         bool      `json:"favorite"`
	InRecycleBin     bool      `json:"inRecycleBin"`
	HasTOTP          bool      `json:"hasTOTP"`
	AutoTypeSequence string    `json:"autoTypeSequence"`
	SSHAttachment    string    `json:"sshAttachment,omitempty"`
	SSHAddAtOpen     bool      `json:"sshAddAtOpen"`
	SSHRemoveAtClose bool      `json:"sshRemoveAtClose"`
	SSHConfirm       bool      `json:"sshConfirm"`
	LastModified     time.Time `json:"lastModified"`
	HistoryCount     int       `json:"historyCount"`
}

// EntrySecret holds decrypted credential fields returned strictly on demand.
type EntrySecret struct {
	EntrySummary
	Password     string            `json:"password"`
	Notes        string            `json:"notes"`
	TOTPURI      string            `json:"totpURI,omitempty"`
	TOTP         *totp.Code        `json:"totp,omitempty"`
	CustomFields map[string]string `json:"customFields,omitempty"`
}

// SSHKeyMaterial contains private key attachment bytes extracted on demand.
type SSHKeyMaterial struct {
	UUID           string
	Title          string
	Username       string
	URL            string
	AttachmentName string
	PrivateKey     []byte
	Passphrase     []byte
	Settings       KeeAgentSettings
}

func (m *SSHKeyMaterial) Zero() {
	mem.ZeroBytes(m.PrivateKey)
	mem.ZeroBytes(m.Passphrase)
	m.PrivateKey = nil
	m.Passphrase = nil
}

type UpsertPasswordInput struct {
	UUID             string   `json:"uuid"`
	Title            string   `json:"title"`
	Username         string   `json:"username"`
	Password         string   `json:"password"`
	URL              string   `json:"url"`
	Notes            string   `json:"notes"`
	Tags             []string `json:"tags"`
	TOTPURI          string   `json:"totpURI"`
	AutoTypeSequence string   `json:"autoTypeSequence"`
	Favorite         bool     `json:"favorite"`
}

type UpsertSSHKeyInput struct {
	UUID             string   `json:"uuid"`
	Title            string   `json:"title"`
	Username         string   `json:"username"`
	URL              string   `json:"url"`
	Notes            string   `json:"notes"`
	Tags             []string `json:"tags"`
	AttachmentName   string   `json:"attachmentName"`
	PrivateKeyPEM    []byte   `json:"-"`
	Passphrase       string   `json:"passphrase"`
	Favorite         bool     `json:"favorite"`
	AddAtOpen        bool     `json:"addAtOpen"`
	RemoveAtClose    bool     `json:"removeAtClose"`
	ConfirmBeforeUse bool     `json:"confirmBeforeUse"`
}

// VaultStore manages an opened KDBX 4.0/4.1 database in memory with zero-loss round-trips.
type VaultStore struct {
	mu          sync.RWMutex
	db          *gokeepasslib.Database
	path        string
	masterPass  []byte
	keyFileData []byte
	unlocked    bool
}

func NewVaultStore() *VaultStore {
	return &VaultStore{}
}

func (s *VaultStore) IsUnlocked() bool {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return s.unlocked
}

func (s *VaultStore) Path() string {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return s.path
}

func buildCredentials(password string, keyFileData []byte) (*gokeepasslib.DBCredentials, error) {
	if len(keyFileData) > 0 && password != "" {
		return gokeepasslib.NewPasswordAndKeyDataCredentials(password, keyFileData)
	}
	if len(keyFileData) > 0 {
		return gokeepasslib.NewKeyDataCredentials(keyFileData)
	}
	return gokeepasslib.NewPasswordCredentials(password), nil
}

func decodeDatabase(data []byte, password string, keyFileData []byte) (*gokeepasslib.Database, error) {
	creds, err := buildCredentials(password, keyFileData)
	if err != nil {
		return nil, fmt.Errorf("build credentials: %w", err)
	}
	db := gokeepasslib.NewDatabase()
	db.Credentials = creds
	if err := gokeepasslib.NewDecoder(bytes.NewReader(data)).Decode(db); err != nil {
		return nil, err
	}
	if err := db.UnlockProtectedEntries(); err != nil {
		return nil, fmt.Errorf("unlock protected entries: %w", err)
	}
	return db, nil
}

func (s *VaultStore) Open(path, password, keyFilePath string) error {
	if strings.TrimSpace(path) == "" {
		return fmt.Errorf("%w: vault path is required", ErrInvalidArgument)
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		return fmt.Errorf("read vault %s: %w", path, err)
	}
	defer mem.ZeroBytes(raw)

	var keyData []byte
	if strings.TrimSpace(keyFilePath) != "" {
		keyData, err = os.ReadFile(keyFilePath)
		if err != nil {
			return fmt.Errorf("read key file %s: %w", keyFilePath, err)
		}
	}

	db, err := decodeDatabase(raw, password, keyData)
	if err != nil {
		mem.ZeroBytes(keyData)
		return fmt.Errorf("open vault %s: %w", path, err)
	}

	s.mu.Lock()
	defer s.mu.Unlock()
	s.clearLocked()
	s.db = db
	s.path = path
	s.masterPass = []byte(password)
	s.keyFileData = keyData
	s.unlocked = true
	return nil
}

// Create initializes a new KDBX 4.0 vault atomically with mode 0600, refuses to overwrite an existing file,
// verifies it via an in-memory round-trip decode, and leaves the store unlocked on success.
func (s *VaultStore) Create(path, password, keyFilePath, databaseName string) error {
	cleanPath := strings.TrimSpace(path)
	if cleanPath == "" {
		return fmt.Errorf("%w: vault path is required", ErrInvalidArgument)
	}
	cleanKeyFile := strings.TrimSpace(keyFilePath)
	if password == "" && cleanKeyFile == "" {
		return fmt.Errorf("%w: master password or key file is required", ErrInvalidArgument)
	}
	if _, err := os.Lstat(cleanPath); err == nil {
		return fmt.Errorf("vault already exists at %s: %w", cleanPath, os.ErrExist)
	} else if !errors.Is(err, os.ErrNotExist) {
		return fmt.Errorf("lstat vault %s: %w", cleanPath, err)
	}

	var keyData []byte
	var err error
	if cleanKeyFile != "" {
		keyData, err = os.ReadFile(cleanKeyFile)
		if err != nil {
			return fmt.Errorf("read key file %s: %w", cleanKeyFile, err)
		}
	}
	keepKeyData := false
	defer func() {
		if !keepKeyData {
			mem.ZeroBytes(keyData)
		}
	}()

	creds, err := buildCredentials(password, keyData)
	if err != nil {
		return fmt.Errorf("build credentials: %w", err)
	}
	dbName := strings.TrimSpace(databaseName)
	if dbName == "" {
		dbName = "TermVault"
	}

	db := gokeepasslib.NewDatabase(gokeepasslib.WithDatabaseKDBXVersion40())
	db.Credentials = creds
	db.Content.Meta.DatabaseName = dbName
	db.Content.Meta.RecycleBinEnabled = newBool(true)

	root := gokeepasslib.NewGroup()
	root.Name = "Root"
	db.Content.Root = &gokeepasslib.RootData{Groups: []gokeepasslib.Group{root}}

	if err := db.LockProtectedEntries(); err != nil {
		return fmt.Errorf("lock protected entries: %w", err)
	}
	var buf bytes.Buffer
	if err := gokeepasslib.NewEncoder(&buf).Encode(db); err != nil {
		return fmt.Errorf("encode new vault: %w", err)
	}
	encoded := buf.Bytes()
	defer mem.ZeroBytes(encoded)

	verifiedDB, err := decodeDatabase(encoded, password, keyData)
	if err != nil {
		return fmt.Errorf("round-trip integrity check failed: %w", err)
	}
	if err := writeFileExclusive0600(cleanPath, encoded); err != nil {
		return err
	}

	s.mu.Lock()
	defer s.mu.Unlock()
	s.clearLocked()
	s.db = verifiedDB
	s.path = cleanPath
	s.masterPass = []byte(password)
	s.keyFileData = keyData
	s.unlocked = true
	keepKeyData = true
	return nil
}

func (s *VaultStore) clearLocked() {
	if s.db != nil && s.db.Content != nil {
		// Best-effort clear of binary attachments and password strings in memory.
		if s.db.Content.InnerHeader != nil {
			for i := range s.db.Content.InnerHeader.Binaries {
				mem.ZeroBytes(s.db.Content.InnerHeader.Binaries[i].Content)
			}
		}
		if s.db.Content.Meta != nil {
			for i := range s.db.Content.Meta.Binaries {
				mem.ZeroBytes(s.db.Content.Meta.Binaries[i].Content)
			}
		}
	}
	mem.ZeroBytes(s.masterPass)
	mem.ZeroBytes(s.keyFileData)
	s.masterPass = nil
	s.keyFileData = nil
	s.db = nil
	s.unlocked = false
}

func (s *VaultStore) Lock() {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.clearLocked()
}

func (s *VaultStore) DatabaseName() string {
	s.mu.RLock()
	defer s.mu.RUnlock()
	if !s.unlocked || s.db == nil || s.db.Content == nil || s.db.Content.Meta == nil {
		return ""
	}
	return s.db.Content.Meta.DatabaseName
}

func (s *VaultStore) Stats() (total, passwordCount, sshCount int) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	if !s.unlocked || s.db == nil {
		return 0, 0, 0
	}
	s.walkEntriesLocked(func(e *gokeepasslib.Entry, _ *gokeepasslib.Group, inBin bool) {
		if inBin {
			return
		}
		total++
		sum := s.summarizeEntryLocked(e, "", false)
		if sum.Kind == EntryKindSSHKey {
			sshCount++
		} else {
			passwordCount++
		}
	})
	return total, passwordCount, sshCount
}

func (s *VaultStore) isRecycleBin(g *gokeepasslib.Group) bool {
	if s.db == nil || s.db.Content == nil || s.db.Content.Meta == nil {
		return false
	}
	binUUID := s.db.Content.Meta.RecycleBinUUID
	return !binUUID.IsZero() && g.UUID.Compare(binUUID)
}

func (s *VaultStore) walkEntriesLocked(fn func(e *gokeepasslib.Entry, g *gokeepasslib.Group, inBin bool)) {
	if s.db == nil || s.db.Content == nil || s.db.Content.Root == nil {
		return
	}
	var walk func(groups []gokeepasslib.Group, parentInBin bool)
	walk = func(groups []gokeepasslib.Group, parentInBin bool) {
		for gi := range groups {
			g := &groups[gi]
			inBin := parentInBin || s.isRecycleBin(g)
			for ei := range g.Entries {
				fn(&g.Entries[ei], g, inBin)
			}
			walk(g.Groups, inBin)
		}
	}
	walk(s.db.Content.Root.Groups, false)
}

func (s *VaultStore) findEntryLocked(u gokeepasslib.UUID) (*gokeepasslib.Entry, *gokeepasslib.Group, int, bool) {
	if s.db == nil || s.db.Content == nil || s.db.Content.Root == nil {
		return nil, nil, -1, false
	}
	var walk func(groups []gokeepasslib.Group, parentInBin bool) (*gokeepasslib.Entry, *gokeepasslib.Group, int, bool)
	walk = func(groups []gokeepasslib.Group, parentInBin bool) (*gokeepasslib.Entry, *gokeepasslib.Group, int, bool) {
		for gi := range groups {
			g := &groups[gi]
			inBin := parentInBin || s.isRecycleBin(g)
			for ei := range g.Entries {
				if g.Entries[ei].UUID.Compare(u) {
					return &g.Entries[ei], g, ei, inBin
				}
			}
			if e, fg, idx, fb := walk(g.Groups, inBin); e != nil {
				return e, fg, idx, fb
			}
		}
		return nil, nil, -1, false
	}
	return walk(s.db.Content.Root.Groups, false)
}

func (s *VaultStore) findBinaryBytesLocked(ref *gokeepasslib.BinaryReference) ([]byte, error) {
	bin := ref.Find(s.db)
	if bin == nil {
		return nil, fmt.Errorf("binary ref %d (%s) not found", ref.Value.ID, ref.Name)
	}
	data, err := bin.GetContentBytes()
	if err != nil {
		return nil, fmt.Errorf("decode binary %s: %w", ref.Name, err)
	}
	return data, nil
}

func isSSHAttachmentName(name string) bool {
	low := strings.ToLower(strings.TrimSpace(name))
	if low == "" || low == strings.ToLower(KeeAgentSettingsAttachmentName) {
		return false
	}
	return strings.HasSuffix(low, ".pem") ||
		strings.HasSuffix(low, ".key") ||
		strings.HasPrefix(low, "id_") ||
		strings.Contains(low, "ssh")
}

func (s *VaultStore) detectKeeAgentLocked(e *gokeepasslib.Entry) (KeeAgentSettings, bool, string) {
	var settings KeeAgentSettings
	hasSettings := false
	fallbackAttachment := ""

	for i := range e.Binaries {
		ref := &e.Binaries[i]
		if strings.EqualFold(ref.Name, KeeAgentSettingsAttachmentName) {
			raw, err := s.findBinaryBytesLocked(ref)
			if err == nil {
				if parsed, perr := ParseKeeAgentSettings(raw); perr == nil {
					settings = parsed
					hasSettings = true
				}
			}
		} else if isSSHAttachmentName(ref.Name) && fallbackAttachment == "" {
			fallbackAttachment = ref.Name
		}
	}

	if hasSettings {
		att := strings.TrimSpace(settings.Location.AttachmentName)
		if att == "" {
			att = fallbackAttachment
		}
		return settings, true, att
	}
	if fallbackAttachment != "" {
		return NewDefaultKeeAgentSettings(fallbackAttachment), true, fallbackAttachment
	}
	return KeeAgentSettings{}, false, ""
}

func (s *VaultStore) summarizeEntryLocked(e *gokeepasslib.Entry, groupName string, inBin bool) EntrySummary {
	settings, isSSH, attName := s.detectKeeAgentLocked(e)
	kind := EntryKindPassword
	if isSSH {
		kind = EntryKindSSHKey
	}
	var modTime time.Time
	if e.Times.LastModificationTime != nil {
		modTime = e.Times.LastModificationTime.Time
	}
	historyCount := 0
	if len(e.Histories) > 0 {
		historyCount = len(e.Histories[0].Entries)
	}
	otpRaw := strings.TrimSpace(e.GetContent("otp"))
	if otpRaw == "" {
		otpRaw = strings.TrimSpace(e.GetContent("TOTP Seed"))
	}
	return EntrySummary{
		UUID:             formatUUID(e.UUID),
		Kind:             kind,
		Title:            e.GetTitle(),
		Username:         e.GetContent("UserName"),
		URL:              e.GetContent("URL"),
		Tags:             splitTags(e.Tags),
		GroupName:        groupName,
		Favorite:         hasTag(e.Tags, FavoriteTag),
		InRecycleBin:     inBin,
		HasTOTP:          otpRaw != "",
		AutoTypeSequence: e.AutoType.DefaultSequence,
		SSHAttachment:    attName,
		SSHAddAtOpen:     isSSH && settings.AddAtDatabaseOpen,
		SSHRemoveAtClose: isSSH && settings.RemoveAtDatabaseClose,
		SSHConfirm:       isSSH && settings.UseConfirmConstraintWhenAdding,
		LastModified:     modTime,
		HistoryCount:     historyCount,
	}
}

func (s *VaultStore) ListEntries(includeRecycleBin bool) ([]EntrySummary, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	if !s.unlocked {
		return nil, ErrLocked
	}
	out := make([]EntrySummary, 0)
	s.walkEntriesLocked(func(e *gokeepasslib.Entry, g *gokeepasslib.Group, inBin bool) {
		if inBin && !includeRecycleBin {
			return
		}
		out = append(out, s.summarizeEntryLocked(e, g.Name, inBin))
	})
	sort.Slice(out, func(i, j int) bool {
		if out[i].Favorite != out[j].Favorite {
			return out[i].Favorite
		}
		return strings.ToLower(out[i].Title) < strings.ToLower(out[j].Title)
	})
	return out, nil
}

func (s *VaultStore) FindEntryUUID(ref string) (string, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	if !s.unlocked {
		return "", ErrLocked
	}
	trimmed := strings.TrimSpace(ref)
	if u, err := parseUUID(trimmed); err == nil {
		if e, _, _, _ := s.findEntryLocked(u); e != nil {
			return formatUUID(e.UUID), nil
		}
	}
	var exact, ci string
	s.walkEntriesLocked(func(e *gokeepasslib.Entry, _ *gokeepasslib.Group, inBin bool) {
		if inBin {
			return
		}
		title := e.GetTitle()
		if title == trimmed && exact == "" {
			exact = formatUUID(e.UUID)
		} else if strings.EqualFold(title, trimmed) && ci == "" {
			ci = formatUUID(e.UUID)
		}
	})
	if exact != "" {
		return exact, nil
	}
	if ci != "" {
		return ci, nil
	}
	return "", fmt.Errorf("%w: %s", ErrEntryNotFound, trimmed)
}

func (s *VaultStore) GetEntrySecret(uuidStr string, now time.Time) (EntrySecret, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	if !s.unlocked {
		return EntrySecret{}, ErrLocked
	}
	u, err := parseUUID(uuidStr)
	if err != nil {
		return EntrySecret{}, err
	}
	e, g, _, inBin := s.findEntryLocked(u)
	if e == nil {
		return EntrySecret{}, ErrEntryNotFound
	}
	sum := s.summarizeEntryLocked(e, g.Name, inBin)
	otpURI := strings.TrimSpace(e.GetContent("otp"))
	if otpURI == "" {
		otpURI = strings.TrimSpace(e.GetContent("TOTP Seed"))
	}
	var totpCode *totp.Code
	if otpURI != "" {
		if cfg, perr := totp.ParseURI(otpURI); perr == nil {
			if code, gerr := totp.Generate(cfg, now); gerr == nil {
				totpCode = &code
			}
			cfg.Zero()
		}
	}
	custom := make(map[string]string)
	for _, vd := range e.Values {
		switch vd.Key {
		case "Title", "UserName", "Password", "URL", "Notes", "otp", "TOTP Seed":
			continue
		default:
			custom[vd.Key] = vd.Value.Content
		}
	}
	return EntrySecret{
		EntrySummary: sum,
		Password:     e.GetPassword(),
		Notes:        e.GetContent("Notes"),
		TOTPURI:      otpURI,
		TOTP:         totpCode,
		CustomFields: custom,
	}, nil
}

func (s *VaultStore) GetSSHKeyMaterial(uuidStr string) (*SSHKeyMaterial, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	if !s.unlocked {
		return nil, ErrLocked
	}
	u, err := parseUUID(uuidStr)
	if err != nil {
		return nil, err
	}
	e, _, _, _ := s.findEntryLocked(u)
	if e == nil {
		return nil, ErrEntryNotFound
	}
	settings, isSSH, attName := s.detectKeeAgentLocked(e)
	if !isSSH || attName == "" {
		return nil, fmt.Errorf("entry %s has no SSH key attachment", uuidStr)
	}
	var keyRef *gokeepasslib.BinaryReference
	for i := range e.Binaries {
		if e.Binaries[i].Name == attName {
			keyRef = &e.Binaries[i]
			break
		}
	}
	if keyRef == nil {
		return nil, fmt.Errorf("SSH key attachment %q missing on entry %s", attName, uuidStr)
	}
	rawKey, err := s.findBinaryBytesLocked(keyRef)
	if err != nil {
		return nil, err
	}
	copied := make([]byte, len(rawKey))
	copy(copied, rawKey)
	return &SSHKeyMaterial{
		UUID:           formatUUID(e.UUID),
		Title:          e.GetTitle(),
		Username:       e.GetContent("UserName"),
		URL:            e.GetContent("URL"),
		AttachmentName: attName,
		PrivateKey:     copied,
		Passphrase:     []byte(e.GetPassword()),
		Settings:       settings,
	}, nil
}

func (s *VaultStore) ListSSHKeyMaterials() ([]*SSHKeyMaterial, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	if !s.unlocked {
		return nil, ErrLocked
	}
	var out []*SSHKeyMaterial
	s.walkEntriesLocked(func(e *gokeepasslib.Entry, _ *gokeepasslib.Group, inBin bool) {
		if inBin {
			return
		}
		settings, isSSH, attName := s.detectKeeAgentLocked(e)
		if !isSSH || attName == "" || !settings.AllowUseOfSshKey {
			return
		}
		var keyRef *gokeepasslib.BinaryReference
		for i := range e.Binaries {
			if e.Binaries[i].Name == attName {
				keyRef = &e.Binaries[i]
				break
			}
		}
		if keyRef == nil {
			return
		}
		rawKey, err := s.findBinaryBytesLocked(keyRef)
		if err != nil {
			return
		}
		copied := make([]byte, len(rawKey))
		copy(copied, rawKey)
		out = append(out, &SSHKeyMaterial{
			UUID:           formatUUID(e.UUID),
			Title:          e.GetTitle(),
			Username:       e.GetContent("UserName"),
			URL:            e.GetContent("URL"),
			AttachmentName: attName,
			PrivateKey:     copied,
			Passphrase:     []byte(e.GetPassword()),
			Settings:       settings,
		})
	})
	return out, nil
}

func setEntryValue(e *gokeepasslib.Entry, key, value string, protected bool) {
	for i := range e.Values {
		if e.Values[i].Key == key {
			e.Values[i].Value.Content = value
			e.Values[i].Value.Protected = newBool(protected)
			return
		}
	}
	e.Values = append(e.Values, gokeepasslib.ValueData{
		Key: key,
		Value: gokeepasslib.V{
			Content:   value,
			Protected: newBool(protected),
		},
	})
}

func deleteEntryValue(e *gokeepasslib.Entry, key string) {
	for i := range e.Values {
		if e.Values[i].Key == key {
			e.Values = append(e.Values[:i], e.Values[i+1:]...)
			return
		}
	}
}

func cloneEntryKeepUUID(e gokeepasslib.Entry) gokeepasslib.Entry {
	cloned := e.Clone()
	cloned.UUID = e.UUID
	return cloned
}

func pushHistory(e *gokeepasslib.Entry) {
	snap := cloneEntryKeepUUID(*e)
	// KDBX forbids nested History inside History entries.
	snap.Histories = nil
	if len(e.Histories) == 0 {
		e.Histories = []gokeepasslib.History{{Entries: []gokeepasslib.Entry{snap}}}
	} else {
		e.Histories[0].Entries = append(e.Histories[0].Entries, snap)
	}
}

func (s *VaultStore) ensureRootGroupLocked() *gokeepasslib.Group {
	if s.db.Content.Root == nil {
		s.db.Content.Root = gokeepasslib.NewRootData()
	}
	if len(s.db.Content.Root.Groups) == 0 {
		root := gokeepasslib.NewGroup()
		root.Name = "Root"
		s.db.Content.Root.Groups = []gokeepasslib.Group{root}
	}
	return &s.db.Content.Root.Groups[0]
}

func (s *VaultStore) UpsertPasswordEntry(in UpsertPasswordInput) (EntrySummary, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if !s.unlocked {
		return EntrySummary{}, ErrLocked
	}
	if strings.TrimSpace(in.Title) == "" {
		return EntrySummary{}, fmt.Errorf("%w: title is required", ErrInvalidArgument)
	}
	if strings.TrimSpace(in.TOTPURI) != "" {
		norm, err := totp.NormalizeToURI(in.TOTPURI, in.Title)
		if err != nil {
			return EntrySummary{}, err
		}
		in.TOTPURI = norm
	}

	now := time.Now().UTC()
	var entry *gokeepasslib.Entry
	var groupName string
	if strings.TrimSpace(in.UUID) != "" {
		u, err := parseUUID(in.UUID)
		if err != nil {
			return EntrySummary{}, err
		}
		existing, g, _, _ := s.findEntryLocked(u)
		if existing == nil {
			return EntrySummary{}, ErrEntryNotFound
		}
		pushHistory(existing)
		entry = existing
		groupName = g.Name
	} else {
		root := s.ensureRootGroupLocked()
		ne := gokeepasslib.NewEntry()
		ne.Times.CreationTime = &w.TimeWrapper{Time: now}
		root.Entries = append(root.Entries, ne)
		entry = &root.Entries[len(root.Entries)-1]
		groupName = root.Name
	}

	setEntryValue(entry, "Title", in.Title, false)
	setEntryValue(entry, "UserName", in.Username, false)
	setEntryValue(entry, "Password", in.Password, true)
	setEntryValue(entry, "URL", in.URL, false)
	setEntryValue(entry, "Notes", in.Notes, false)
	if in.TOTPURI != "" {
		setEntryValue(entry, "otp", in.TOTPURI, true)
	} else {
		deleteEntryValue(entry, "otp")
	}
	entry.Tags = joinTags(in.Tags, in.Favorite)
	entry.AutoType.Enabled.Bool = true
	entry.AutoType.DefaultSequence = in.AutoTypeSequence
	entry.Times.LastModificationTime = &w.TimeWrapper{Time: now}
	entry.Times.LastAccessTime = &w.TimeWrapper{Time: now}

	return s.summarizeEntryLocked(entry, groupName, false), nil
}

func (s *VaultStore) upsertBinaryRefLocked(e *gokeepasslib.Entry, name string, data []byte) {
	bin := s.db.AddBinary(data)
	for i := range e.Binaries {
		if e.Binaries[i].Name == name {
			e.Binaries[i].Value.ID = bin.ID
			return
		}
	}
	e.Binaries = append(e.Binaries, gokeepasslib.NewBinaryReference(name, bin.ID))
}

func (s *VaultStore) UpsertSSHKeyEntry(in UpsertSSHKeyInput) (EntrySummary, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if !s.unlocked {
		return EntrySummary{}, ErrLocked
	}
	if strings.TrimSpace(in.Title) == "" {
		return EntrySummary{}, fmt.Errorf("%w: title is required", ErrInvalidArgument)
	}
	now := time.Now().UTC()
	var entry *gokeepasslib.Entry
	var groupName string
	var settings KeeAgentSettings
	existingFound := false

	if strings.TrimSpace(in.UUID) != "" {
		u, err := parseUUID(in.UUID)
		if err != nil {
			return EntrySummary{}, err
		}
		existing, g, _, _ := s.findEntryLocked(u)
		if existing == nil {
			return EntrySummary{}, ErrEntryNotFound
		}
		pushHistory(existing)
		entry = existing
		groupName = g.Name
		settings, existingFound, _ = s.detectKeeAgentLocked(existing)
	} else {
		if len(in.PrivateKeyPEM) == 0 {
			return EntrySummary{}, fmt.Errorf("%w: private key material is required for new SSH entry", ErrInvalidArgument)
		}
		root := s.ensureRootGroupLocked()
		ne := gokeepasslib.NewEntry()
		ne.Times.CreationTime = &w.TimeWrapper{Time: now}
		root.Entries = append(root.Entries, ne)
		entry = &root.Entries[len(root.Entries)-1]
		groupName = root.Name
	}

	attName := strings.TrimSpace(in.AttachmentName)
	if attName == "" {
		if existingFound && settings.Location.AttachmentName != "" {
			attName = settings.Location.AttachmentName
		} else {
			attName = sanitizeAttachmentName(in.Title)
		}
	}

	if !existingFound {
		settings = NewDefaultKeeAgentSettings(attName)
	}
	settings.AllowUseOfSshKey = true
	settings.AddAtDatabaseOpen = in.AddAtOpen
	settings.RemoveAtDatabaseClose = in.RemoveAtClose
	settings.UseConfirmConstraintWhenAdding = in.ConfirmBeforeUse
	settings.Location.SelectedType = "attachment"
	settings.Location.AttachmentName = attName

	settingsXML, err := settings.MarshalXMLBytes()
	if err != nil {
		return EntrySummary{}, fmt.Errorf("marshal KeeAgent.settings: %w", err)
	}

	if len(in.PrivateKeyPEM) > 0 {
		s.upsertBinaryRefLocked(entry, attName, in.PrivateKeyPEM)
	}
	s.upsertBinaryRefLocked(entry, KeeAgentSettingsAttachmentName, settingsXML)

	setEntryValue(entry, "Title", in.Title, false)
	setEntryValue(entry, "UserName", in.Username, false)
	setEntryValue(entry, "Password", in.Passphrase, true)
	setEntryValue(entry, "URL", in.URL, false)
	setEntryValue(entry, "Notes", in.Notes, false)
	entry.Tags = joinTags(in.Tags, in.Favorite)
	entry.Times.LastModificationTime = &w.TimeWrapper{Time: now}
	entry.Times.LastAccessTime = &w.TimeWrapper{Time: now}

	return s.summarizeEntryLocked(entry, groupName, false), nil
}

func sanitizeAttachmentName(title string) string {
	clean := strings.TrimSpace(strings.ToLower(title))
	clean = strings.Map(func(r rune) rune {
		if (r >= 'a' && r <= 'z') || (r >= '0' && r <= '9') || r == '-' || r == '_' || r == '.' {
			return r
		}
		return '_'
	}, clean)
	if clean == "" {
		clean = "id_ed25519"
	}
	if !strings.HasSuffix(clean, ".pem") && !strings.HasPrefix(clean, "id_") {
		clean = "id_" + clean
	}
	return clean
}

func (s *VaultStore) ensureRecycleBinLocked() *gokeepasslib.Group {
	root := s.ensureRootGroupLocked()
	if s.db.Content.Meta == nil {
		s.db.Content.Meta = gokeepasslib.NewMetaData()
	}
	binUUID := s.db.Content.Meta.RecycleBinUUID
	if !binUUID.IsZero() {
		for i := range root.Groups {
			if root.Groups[i].UUID.Compare(binUUID) {
				return &root.Groups[i]
			}
		}
	}
	bin := gokeepasslib.NewGroup()
	bin.Name = "Recycle Bin"
	s.db.Content.Meta.RecycleBinEnabled.Bool = true
	s.db.Content.Meta.RecycleBinUUID = bin.UUID
	root.Groups = append(root.Groups, bin)
	return &root.Groups[len(root.Groups)-1]
}

func (s *VaultStore) DeleteEntry(uuidStr string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if !s.unlocked {
		return ErrLocked
	}
	u, err := parseUUID(uuidStr)
	if err != nil {
		return err
	}
	e, g, idx, inBin := s.findEntryLocked(u)
	if e == nil {
		return ErrEntryNotFound
	}
	if inBin {
		// Permanently remove from recycle bin and record DeletedObject.
		g.Entries = append(g.Entries[:idx], g.Entries[idx+1:]...)
		now := time.Now().UTC()
		s.db.Content.Root.DeletedObjects = append(s.db.Content.Root.DeletedObjects, gokeepasslib.DeletedObjectData{
			UUID:         u,
			DeletionTime: &w.TimeWrapper{Time: now},
		})
		return nil
	}
	moved := cloneEntryKeepUUID(*e)
	g.Entries = append(g.Entries[:idx], g.Entries[idx+1:]...)
	bin := s.ensureRecycleBinLocked()
	moved.Times.LocationChanged = &w.TimeWrapper{Time: time.Now().UTC()}
	bin.Entries = append(bin.Entries, moved)
	return nil
}

func (s *VaultStore) RestoreEntry(uuidStr string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if !s.unlocked {
		return ErrLocked
	}
	u, err := parseUUID(uuidStr)
	if err != nil {
		return err
	}
	e, g, idx, inBin := s.findEntryLocked(u)
	if e == nil {
		return ErrEntryNotFound
	}
	if !inBin {
		return nil
	}
	moved := cloneEntryKeepUUID(*e)
	g.Entries = append(g.Entries[:idx], g.Entries[idx+1:]...)
	root := s.ensureRootGroupLocked()
	moved.Times.LocationChanged = &w.TimeWrapper{Time: time.Now().UTC()}
	root.Entries = append(root.Entries, moved)
	return nil
}

func (s *VaultStore) countEntriesAndBinariesLocked(db *gokeepasslib.Database) (entries int, binaries int) {
	if db == nil || db.Content == nil || db.Content.Root == nil {
		return 0, 0
	}
	var walk func(groups []gokeepasslib.Group)
	walk = func(groups []gokeepasslib.Group) {
		for i := range groups {
			entries += len(groups[i].Entries)
			walk(groups[i].Groups)
		}
	}
	walk(db.Content.Root.Groups)
	if db.Content.InnerHeader != nil {
		binaries = len(db.Content.InnerHeader.Binaries)
	} else if db.Content.Meta != nil {
		binaries = len(db.Content.Meta.Binaries)
	}
	return entries, binaries
}

func (s *VaultStore) encodeAndVerifyLocked() ([]byte, error) {
	wantEntries, wantBins := s.countEntriesAndBinariesLocked(s.db)
	if err := s.db.LockProtectedEntries(); err != nil {
		return nil, fmt.Errorf("lock protected entries before encode: %w", err)
	}
	var buf bytes.Buffer
	encErr := gokeepasslib.NewEncoder(&buf).Encode(s.db)
	// Always restore in-memory database back to unlocked state.
	unlockErr := s.db.UnlockProtectedEntries()
	if encErr != nil {
		return nil, fmt.Errorf("encode database: %w", encErr)
	}
	if unlockErr != nil {
		return nil, fmt.Errorf("re-unlock database after encode: %w", unlockErr)
	}

	encoded := buf.Bytes()
	verifyDB, err := decodeDatabase(encoded, string(s.masterPass), s.keyFileData)
	if err != nil {
		return nil, fmt.Errorf("round-trip integrity check failed: %w", err)
	}
	gotEntries, gotBins := s.countEntriesAndBinariesLocked(verifyDB)
	if gotEntries != wantEntries || gotBins != wantBins {
		return nil, fmt.Errorf("round-trip count mismatch: entries %d!=%d binaries %d!=%d", gotEntries, wantEntries, gotBins, wantBins)
	}
	return encoded, nil
}

func writeFileAtomic0600(path string, data []byte) error {
	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return fmt.Errorf("create dir %s: %w", dir, err)
	}
	tmp, err := os.CreateTemp(dir, ".termvault-*.tmp")
	if err != nil {
		return fmt.Errorf("create temp file in %s: %w", dir, err)
	}
	tmpPath := tmp.Name()
	success := false
	defer func() {
		if !success {
			_ = os.Remove(tmpPath)
		}
	}()
	if err := tmp.Chmod(0o600); err != nil {
		_ = tmp.Close()
		return fmt.Errorf("chmod temp file: %w", err)
	}
	if _, err := tmp.Write(data); err != nil {
		_ = tmp.Close()
		return fmt.Errorf("write temp file: %w", err)
	}
	if err := tmp.Sync(); err != nil {
		_ = tmp.Close()
		return fmt.Errorf("fsync temp file: %w", err)
	}
	if err := tmp.Close(); err != nil {
		return fmt.Errorf("close temp file: %w", err)
	}
	if err := os.Rename(tmpPath, path); err != nil {
		return fmt.Errorf("rename temp file to %s: %w", path, err)
	}
	if err := os.Chmod(path, 0o600); err != nil {
		return fmt.Errorf("chmod final file %s: %w", path, err)
	}
	success = true
	return nil
}

func writeFileExclusive0600(path string, data []byte) error {
	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return fmt.Errorf("create dir %s: %w", dir, err)
	}
	f, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
	if err != nil {
		if errors.Is(err, os.ErrExist) {
			return fmt.Errorf("vault already exists at %s: %w", path, os.ErrExist)
		}
		return fmt.Errorf("create vault file %s: %w", path, err)
	}
	success := false
	defer func() {
		if !success {
			_ = os.Remove(path)
		}
	}()
	if err := f.Chmod(0o600); err != nil {
		_ = f.Close()
		return fmt.Errorf("chmod vault file: %w", err)
	}
	if _, err := f.Write(data); err != nil {
		_ = f.Close()
		return fmt.Errorf("write vault file: %w", err)
	}
	if err := f.Sync(); err != nil {
		_ = f.Close()
		return fmt.Errorf("fsync vault file: %w", err)
	}
	if err := f.Close(); err != nil {
		return fmt.Errorf("close vault file: %w", err)
	}
	success = true
	return nil
}

func backupExistingFile(path string) error {
	src, err := os.Open(path)
	if err != nil {
		if os.IsNotExist(err) {
			return nil
		}
		return fmt.Errorf("open existing vault for backup: %w", err)
	}
	defer src.Close()
	data, err := io.ReadAll(src)
	if err != nil {
		return fmt.Errorf("read existing vault for backup: %w", err)
	}
	defer mem.ZeroBytes(data)

	ext := filepath.Ext(path)
	stem := strings.TrimSuffix(filepath.Base(path), ext)
	backupPath := filepath.Join(filepath.Dir(path), stem+".old"+ext)
	return writeFileAtomic0600(backupPath, data)
}

// SaveAtomic verifies encoding via round-trip decode, saves <name>.old.kdbx (0600), and atomically writes path (0600).
func (s *VaultStore) SaveAtomic(targetPath string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if !s.unlocked {
		return ErrLocked
	}
	if strings.TrimSpace(targetPath) == "" {
		targetPath = s.path
	}
	encoded, err := s.encodeAndVerifyLocked()
	if err != nil {
		return err
	}
	defer mem.ZeroBytes(encoded)

	if err := backupExistingFile(targetPath); err != nil {
		return err
	}
	if err := writeFileAtomic0600(targetPath, encoded); err != nil {
		return err
	}
	s.path = targetPath
	return nil
}

// BackupSnapshot writes a verified 0600 snapshot copy to dstPath without altering the main vault path.
func (s *VaultStore) BackupSnapshot(dstPath string) error {
	s.mu.RLock()
	defer s.mu.RUnlock()
	if !s.unlocked {
		return ErrLocked
	}
	raw, err := os.ReadFile(s.path)
	if err != nil {
		return fmt.Errorf("read current vault for snapshot: %w", err)
	}
	defer mem.ZeroBytes(raw)
	return writeFileAtomic0600(dstPath, raw)
}

// MergeFromFile merges entries from another KDBX file using the same credentials.
func (s *VaultStore) MergeFromFile(remotePath string) (MergeReport, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if !s.unlocked {
		return MergeReport{}, ErrLocked
	}
	raw, err := os.ReadFile(remotePath)
	if err != nil {
		return MergeReport{}, fmt.Errorf("read remote conflict file %s: %w", remotePath, err)
	}
	defer mem.ZeroBytes(raw)
	remoteDB, err := decodeDatabase(raw, string(s.masterPass), s.keyFileData)
	if err != nil {
		return MergeReport{}, fmt.Errorf("decode remote conflict file %s: %w", remotePath, err)
	}
	return MergeVaults(s.db, remoteDB)
}
