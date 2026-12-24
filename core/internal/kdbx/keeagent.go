package kdbx

import (
	"bytes"
	"encoding/xml"
	"fmt"
	"io"
	"strings"
)

const KeeAgentSettingsAttachmentName = "KeeAgent.settings"

// KeeAgentLocation maps the <Location> element inside KeeAgent.settings.
type KeeAgentLocation struct {
	SelectedType             string    `xml:"SelectedType,omitempty"`
	AttachmentName           string    `xml:"AttachmentName,omitempty"`
	SaveAttachmentToTempFile bool      `xml:"SaveAttachmentToTempFile"`
	FileName                 string    `xml:"FileName,omitempty"`
	Unknown                  []RawNode `xml:"-"`
}

// RawNode preserves unrecognized XML elements so KeePassXC metadata is never dropped on save.
type RawNode struct {
	Raw []byte
}

// KeeAgentSettings models KeePassXC / KeeAgent's XML attachment format.
type KeeAgentSettings struct {
	AllowUseOfSshKey                 bool
	AddAtDatabaseOpen                bool
	RemoveAtDatabaseClose            bool
	UseConfirmConstraintWhenAdding   bool
	UseLifetimeConstraintWhenAdding  bool
	LifetimeConstraintDuration       int
	Location                         KeeAgentLocation
	unknownElements                  [][]byte
	rawAttrs                         []xml.Attr
}

func NewDefaultKeeAgentSettings(attachmentName string) KeeAgentSettings {
	return KeeAgentSettings{
		AllowUseOfSshKey:                true,
		AddAtDatabaseOpen:               true,
		RemoveAtDatabaseClose:           true,
		UseConfirmConstraintWhenAdding:  false,
		UseLifetimeConstraintWhenAdding: false,
		LifetimeConstraintDuration:      600,
		Location: KeeAgentLocation{
			SelectedType:             "attachment",
			AttachmentName:           attachmentName,
			SaveAttachmentToTempFile: false,
		},
		rawAttrs: []xml.Attr{
			{Name: xml.Name{Local: "xmlns:xsd"}, Value: "http://www.w3.org/2001/XMLSchema"},
			{Name: xml.Name{Local: "xmlns:xsi"}, Value: "http://www.w3.org/2001/XMLSchema-instance"},
		},
	}
}

func readRawElement(dec *xml.Decoder, start xml.StartElement) ([]byte, error) {
	var buf bytes.Buffer
	enc := xml.NewEncoder(&buf)
	if err := enc.EncodeToken(start); err != nil {
		return nil, err
	}
	depth := 1
	for depth > 0 {
		tok, err := dec.Token()
		if err != nil {
			return nil, err
		}
		if err := enc.EncodeToken(tok); err != nil {
			return nil, err
		}
		switch tok.(type) {
		case xml.StartElement:
			depth++
		case xml.EndElement:
			depth--
		}
	}
	if err := enc.Flush(); err != nil {
		return nil, err
	}
	return buf.Bytes(), nil
}

func decodeText(dec *xml.Decoder) (string, error) {
	var s string
	if err := dec.DecodeElement(&s, nil); err != nil {
		return "", err
	}
	return strings.TrimSpace(s), nil
}

func ParseKeeAgentSettings(data []byte) (KeeAgentSettings, error) {
	dec := xml.NewDecoder(bytes.NewReader(data))
	var settings KeeAgentSettings
	for {
		tok, err := dec.Token()
		if err == io.EOF {
			break
		}
		if err != nil {
			return KeeAgentSettings{}, fmt.Errorf("parse KeeAgent.settings header: %w", err)
		}
		start, ok := tok.(xml.StartElement)
		if !ok {
			continue
		}
		if start.Name.Local != "EntrySettings" {
			return KeeAgentSettings{}, fmt.Errorf("unexpected root element %q in KeeAgent.settings", start.Name.Local)
		}
		settings.rawAttrs = append([]xml.Attr(nil), start.Attr...)
		for {
			innerTok, err := dec.Token()
			if err != nil {
				return KeeAgentSettings{}, fmt.Errorf("parse KeeAgent.settings body: %w", err)
			}
			switch t := innerTok.(type) {
			case xml.StartElement:
				switch t.Name.Local {
				case "AllowUseOfSshKey":
					if err := dec.DecodeElement(&settings.AllowUseOfSshKey, &t); err != nil {
						return KeeAgentSettings{}, fmt.Errorf("decode AllowUseOfSshKey: %w", err)
					}
				case "AddAtDatabaseOpen":
					if err := dec.DecodeElement(&settings.AddAtDatabaseOpen, &t); err != nil {
						return KeeAgentSettings{}, fmt.Errorf("decode AddAtDatabaseOpen: %w", err)
					}
				case "RemoveAtDatabaseClose":
					if err := dec.DecodeElement(&settings.RemoveAtDatabaseClose, &t); err != nil {
						return KeeAgentSettings{}, fmt.Errorf("decode RemoveAtDatabaseClose: %w", err)
					}
				case "UseConfirmConstraintWhenAdding":
					if err := dec.DecodeElement(&settings.UseConfirmConstraintWhenAdding, &t); err != nil {
						return KeeAgentSettings{}, fmt.Errorf("decode UseConfirmConstraintWhenAdding: %w", err)
					}
				case "UseLifetimeConstraintWhenAdding":
					if err := dec.DecodeElement(&settings.UseLifetimeConstraintWhenAdding, &t); err != nil {
						return KeeAgentSettings{}, fmt.Errorf("decode UseLifetimeConstraintWhenAdding: %w", err)
					}
				case "LifetimeConstraintDuration":
					if err := dec.DecodeElement(&settings.LifetimeConstraintDuration, &t); err != nil {
						return KeeAgentSettings{}, fmt.Errorf("decode LifetimeConstraintDuration: %w", err)
					}
				case "Location":
					if err := dec.DecodeElement(&settings.Location, &t); err != nil {
						return KeeAgentSettings{}, fmt.Errorf("decode Location: %w", err)
					}
				default:
					raw, err := readRawElement(dec, t)
					if err != nil {
						return KeeAgentSettings{}, fmt.Errorf("preserve unknown element %q: %w", t.Name.Local, err)
					}
					settings.unknownElements = append(settings.unknownElements, raw)
				}
			case xml.EndElement:
				return settings, nil
			}
		}
	}
	return KeeAgentSettings{}, fmt.Errorf("missing EntrySettings element in KeeAgent.settings")
}

func (s KeeAgentSettings) MarshalXMLBytes() ([]byte, error) {
	var buf bytes.Buffer
	buf.WriteString(xml.Header)
	buf.WriteString("<EntrySettings")
	attrs := s.rawAttrs
	if len(attrs) == 0 {
		attrs = []xml.Attr{
			{Name: xml.Name{Local: "xmlns:xsd"}, Value: "http://www.w3.org/2001/XMLSchema"},
			{Name: xml.Name{Local: "xmlns:xsi"}, Value: "http://www.w3.org/2001/XMLSchema-instance"},
		}
	}
	for _, a := range attrs {
		buf.WriteString(" ")
		buf.WriteString(a.Name.Local)
		buf.WriteString(`="`)
		_ = xml.EscapeText(&buf, []byte(a.Value))
		buf.WriteString(`"`)
	}
	buf.WriteString(">\n")

	writeBool := func(name string, val bool) {
		v := "false"
		if val {
			v = "true"
		}
		fmt.Fprintf(&buf, "  <%s>%s</%s>\n", name, v, name)
	}
	writeBool("AllowUseOfSshKey", s.AllowUseOfSshKey)
	writeBool("AddAtDatabaseOpen", s.AddAtDatabaseOpen)
	writeBool("RemoveAtDatabaseClose", s.RemoveAtDatabaseClose)
	writeBool("UseConfirmConstraintWhenAdding", s.UseConfirmConstraintWhenAdding)
	writeBool("UseLifetimeConstraintWhenAdding", s.UseLifetimeConstraintWhenAdding)
	fmt.Fprintf(&buf, "  <LifetimeConstraintDuration>%d</LifetimeConstraintDuration>\n", s.LifetimeConstraintDuration)

	buf.WriteString("  <Location>\n")
	fmt.Fprintf(&buf, "    <SelectedType>")
	_ = xml.EscapeText(&buf, []byte(s.Location.SelectedType))
	buf.WriteString("</SelectedType>\n")
	fmt.Fprintf(&buf, "    <AttachmentName>")
	_ = xml.EscapeText(&buf, []byte(s.Location.AttachmentName))
	buf.WriteString("</AttachmentName>\n")
	saveTmp := "false"
	if s.Location.SaveAttachmentToTempFile {
		saveTmp = "true"
	}
	fmt.Fprintf(&buf, "    <SaveAttachmentToTempFile>%s</SaveAttachmentToTempFile>\n", saveTmp)
	if s.Location.FileName == "" {
		buf.WriteString("    <FileName />\n")
	} else {
		buf.WriteString("    <FileName>")
		_ = xml.EscapeText(&buf, []byte(s.Location.FileName))
		buf.WriteString("</FileName>\n")
	}
	buf.WriteString("  </Location>\n")

	for _, raw := range s.unknownElements {
		buf.WriteString("  ")
		buf.Write(raw)
		buf.WriteString("\n")
	}
	buf.WriteString("</EntrySettings>\n")
	return buf.Bytes(), nil
}
