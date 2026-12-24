package kdbx

import (
	"fmt"
	"time"

	"github.com/tobischo/gokeepasslib/v3"
)

// MergeReport summarizes the outcome of merging two KDBX databases.
type MergeReport struct {
	Added              int `json:"added"`
	Updated            int `json:"updated"`
	ConflictsPreserved int `json:"conflictsPreserved"`
	Unchanged          int `json:"unchanged"`
}

func entryModTime(e *gokeepasslib.Entry) time.Time {
	if e == nil || e.Times.LastModificationTime == nil {
		return time.Time{}
	}
	return e.Times.LastModificationTime.Time
}

func cloneWithRemoteBinaries(targetDB, sourceDB *gokeepasslib.Database, srcEntry *gokeepasslib.Entry) (gokeepasslib.Entry, error) {
	cloned := cloneEntryKeepUUID(*srcEntry)
	for i := range cloned.Binaries {
		ref := &cloned.Binaries[i]
		bin := ref.Find(sourceDB)
		if bin == nil {
			continue
		}
		data, err := bin.GetContentBytes()
		if err != nil {
			return cloned, fmt.Errorf("extract binary %s during merge: %w", ref.Name, err)
		}
		newBin := targetDB.AddBinary(data)
		ref.Value.ID = newBin.ID
	}
	return cloned, nil
}

func indexEntries(db *gokeepasslib.Database) map[string]*gokeepasslib.Entry {
	idx := make(map[string]*gokeepasslib.Entry)
	if db == nil || db.Content == nil || db.Content.Root == nil {
		return idx
	}
	var walk func(groups []gokeepasslib.Group)
	walk = func(groups []gokeepasslib.Group) {
		for gi := range groups {
			g := &groups[gi]
			for ei := range g.Entries {
				e := &g.Entries[ei]
				idx[formatUUID(e.UUID)] = e
			}
			walk(g.Groups)
		}
	}
	walk(db.Content.Root.Groups)
	return idx
}

func replaceEntry(db *gokeepasslib.Database, uuid gokeepasslib.UUID, replacement gokeepasslib.Entry) bool {
	var walk func(groups []gokeepasslib.Group) bool
	walk = func(groups []gokeepasslib.Group) bool {
		for gi := range groups {
			g := &groups[gi]
			for ei := range g.Entries {
				if g.Entries[ei].UUID.Compare(uuid) {
					g.Entries[ei] = replacement
					return true
				}
			}
			if walk(g.Groups) {
				return true
			}
		}
		return false
	}
	return walk(db.Content.Root.Groups)
}

func appendHistoryEntry(target *gokeepasslib.Entry, older gokeepasslib.Entry) {
	older.Histories = nil
	if len(target.Histories) == 0 {
		target.Histories = []gokeepasslib.History{{Entries: []gokeepasslib.Entry{older}}}
		return
	}
	target.Histories[0].Entries = append(target.Histories[0].Entries, older)
}

// MergeVaults merges entries from remote into local by UUID + LastModificationTime without dropping older versions.
func MergeVaults(local, remote *gokeepasslib.Database) (MergeReport, error) {
	var report MergeReport
	if local == nil || remote == nil || local.Content == nil || remote.Content == nil {
		return report, fmt.Errorf("cannot merge nil database")
	}
	if local.Content.Root == nil {
		local.Content.Root = gokeepasslib.NewRootData()
	}
	if len(local.Content.Root.Groups) == 0 {
		root := gokeepasslib.NewGroup()
		root.Name = "Root"
		local.Content.Root.Groups = []gokeepasslib.Group{root}
	}
	if remote.Content.Root == nil {
		return report, nil
	}

	localIdx := indexEntries(local)
	var walkRemote func(groups []gokeepasslib.Group) error
	walkRemote = func(groups []gokeepasslib.Group) error {
		for gi := range groups {
			rg := &groups[gi]
			for ei := range rg.Entries {
				re := &rg.Entries[ei]
				key := formatUUID(re.UUID)
				le, exists := localIdx[key]
				if !exists {
					cloned, err := cloneWithRemoteBinaries(local, remote, re)
					if err != nil {
						return err
					}
					local.Content.Root.Groups[0].Entries = append(local.Content.Root.Groups[0].Entries, cloned)
					localIdx[key] = &local.Content.Root.Groups[0].Entries[len(local.Content.Root.Groups[0].Entries)-1]
					report.Added++
					continue
				}

				lt := entryModTime(le)
				rt := entryModTime(re)
				switch {
				case rt.After(lt):
					olderLocal := cloneEntryKeepUUID(*le)
					newerRemote, err := cloneWithRemoteBinaries(local, remote, re)
					if err != nil {
						return err
					}
					appendHistoryEntry(&newerRemote, olderLocal)
					replaceEntry(local, re.UUID, newerRemote)
					report.Updated++
					report.ConflictsPreserved++
				case lt.After(rt):
					olderRemote, err := cloneWithRemoteBinaries(local, remote, re)
					if err != nil {
						return err
					}
					appendHistoryEntry(le, olderRemote)
					report.ConflictsPreserved++
				default:
					report.Unchanged++
				}
			}
			if err := walkRemote(rg.Groups); err != nil {
				return err
			}
		}
		return nil
	}
	if err := walkRemote(remote.Content.Root.Groups); err != nil {
		return report, err
	}
	return report, nil
}
