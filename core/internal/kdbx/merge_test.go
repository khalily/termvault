package kdbx

import (
	"testing"
	"time"

	"github.com/tobischo/gokeepasslib/v3"
	w "github.com/tobischo/gokeepasslib/v3/wrappers"
)

func makeEntryWithTime(uuid gokeepasslib.UUID, title, pw string, modTime time.Time) gokeepasslib.Entry {
	e := gokeepasslib.NewEntry()
	e.UUID = uuid
	e.Values = []gokeepasslib.ValueData{
		{Key: "Title", Value: gokeepasslib.V{Content: title}},
		{Key: "Password", Value: gokeepasslib.V{Content: pw, Protected: newBool(true)}},
	}
	e.Times.CreationTime = &w.TimeWrapper{Time: modTime.Add(-time.Hour)}
	e.Times.LastModificationTime = &w.TimeWrapper{Time: modTime}
	return e
}

func TestMergeVaultsCombinesNewAndKeepsHistory(t *testing.T) {
	sharedUUID := gokeepasslib.NewUUID()
	localOnlyUUID := gokeepasslib.NewUUID()
	remoteOnlyUUID := gokeepasslib.NewUUID()
	baseTime := time.Date(2026, 12, 24, 10, 0, 0, 0, time.UTC)

	local := gokeepasslib.NewDatabase(gokeepasslib.WithDatabaseKDBXVersion40())
	localRoot := gokeepasslib.NewGroup()
	localRoot.Name = "Root"
	localRoot.Entries = []gokeepasslib.Entry{
		makeEntryWithTime(sharedUUID, "shared", "local-older-pw", baseTime),
		makeEntryWithTime(localOnlyUUID, "local-only", "lpw", baseTime),
	}
	local.Content.Root = &gokeepasslib.RootData{Groups: []gokeepasslib.Group{localRoot}}

	remote := gokeepasslib.NewDatabase(gokeepasslib.WithDatabaseKDBXVersion40())
	remoteRoot := gokeepasslib.NewGroup()
	remoteRoot.Name = "Root"
	remoteRoot.Entries = []gokeepasslib.Entry{
		makeEntryWithTime(sharedUUID, "shared", "remote-newer-pw", baseTime.Add(5*time.Minute)),
		makeEntryWithTime(remoteOnlyUUID, "remote-only", "rpw", baseTime.Add(2*time.Minute)),
	}
	remote.Content.Root = &gokeepasslib.RootData{Groups: []gokeepasslib.Group{remoteRoot}}

	report, err := MergeVaults(local, remote)
	if err != nil {
		t.Fatalf("MergeVaults failed: %v", err)
	}
	if report.Added != 1 || report.Updated != 1 || report.ConflictsPreserved != 1 {
		t.Fatalf("unexpected merge report: %+v", report)
	}

	entries := local.Content.Root.Groups[0].Entries
	if len(entries) != 3 {
		t.Fatalf("expected 3 merged entries, got %d", len(entries))
	}
	var shared *gokeepasslib.Entry
	for i := range entries {
		if entries[i].UUID.Compare(sharedUUID) {
			shared = &entries[i]
		}
	}
	if shared == nil {
		t.Fatalf("shared entry missing")
	}
	if shared.GetPassword() != "remote-newer-pw" {
		t.Fatalf("expected remote newer password to win, got %q", shared.GetPassword())
	}
	if len(shared.Histories) == 0 || len(shared.Histories[0].Entries) != 1 || shared.Histories[0].Entries[0].GetPassword() != "local-older-pw" {
		t.Fatalf("expected older local password to be preserved in History, got %+v", shared.Histories)
	}
}
