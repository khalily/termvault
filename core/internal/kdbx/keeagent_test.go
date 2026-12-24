package kdbx

import (
	"strings"
	"testing"
)

func TestParseAndMarshalKeeAgentSettingsPreservesUnknown(t *testing.T) {
	const raw = `<?xml version="1.0" encoding="utf-8"?>
<EntrySettings xmlns:xsd="http://www.w3.org/2001/XMLSchema" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
  <AllowUseOfSshKey>true</AllowUseOfSshKey>
  <AddAtDatabaseOpen>true</AddAtDatabaseOpen>
  <RemoveAtDatabaseClose>true</RemoveAtDatabaseClose>
  <UseConfirmConstraintWhenAdding>true</UseConfirmConstraintWhenAdding>
  <UseLifetimeConstraintWhenAdding>false</UseLifetimeConstraintWhenAdding>
  <LifetimeConstraintDuration>600</LifetimeConstraintDuration>
  <Location>
    <SelectedType>attachment</SelectedType>
    <AttachmentName>root@server-example-1.pem</AttachmentName>
    <SaveAttachmentToTempFile>false</SaveAttachmentToTempFile>
    <FileName />
  </Location>
  <CustomFutureFlag>keep-me</CustomFutureFlag>
</EntrySettings>`

	settings, err := ParseKeeAgentSettings([]byte(raw))
	if err != nil {
		t.Fatalf("ParseKeeAgentSettings failed: %v", err)
	}
	if !settings.AllowUseOfSshKey || !settings.AddAtDatabaseOpen || !settings.RemoveAtDatabaseClose || !settings.UseConfirmConstraintWhenAdding {
		t.Fatalf("unexpected bool flags: %+v", settings)
	}
	if settings.Location.SelectedType != "attachment" || settings.Location.AttachmentName != "root@server-example-1.pem" {
		t.Fatalf("unexpected location: %+v", settings.Location)
	}
	if settings.LifetimeConstraintDuration != 600 {
		t.Fatalf("unexpected lifetime: %d", settings.LifetimeConstraintDuration)
	}

	out, err := settings.MarshalXMLBytes()
	if err != nil {
		t.Fatalf("MarshalXMLBytes failed: %v", err)
	}
	s := string(out)
	if !strings.Contains(s, "root@server-example-1.pem") {
		t.Fatalf("missing attachment name in marshaled xml: %s", s)
	}
	if !strings.Contains(s, "<CustomFutureFlag>keep-me</CustomFutureFlag>") {
		t.Fatalf("unknown XML element was not preserved: %s", s)
	}
}

func TestDefaultKeeAgentSettingsRoundTrip(t *testing.T) {
	settings := NewDefaultKeeAgentSettings("id_ed25519_prod")
	settings.UseConfirmConstraintWhenAdding = true
	data, err := settings.MarshalXMLBytes()
	if err != nil {
		t.Fatalf("marshal failed: %v", err)
	}
	reparsed, err := ParseKeeAgentSettings(data)
	if err != nil {
		t.Fatalf("reparse failed: %v", err)
	}
	if !reparsed.AllowUseOfSshKey || !reparsed.AddAtDatabaseOpen || !reparsed.RemoveAtDatabaseClose {
		t.Fatalf("flags lost in round-trip: %+v", reparsed)
	}
	if !reparsed.UseConfirmConstraintWhenAdding {
		t.Fatalf("confirm flag lost in round-trip")
	}
	if reparsed.Location.AttachmentName != "id_ed25519_prod" || reparsed.Location.SelectedType != "attachment" {
		t.Fatalf("location mismatch: %+v", reparsed.Location)
	}
}
