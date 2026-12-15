package djsync

import (
	"bytes"
	"encoding/json"
	"encoding/xml"
	"errors"
	"strconv"
)

type Preference struct {
	Type  string `json:"type"`
	Value any    `json:"value"`
}
type prefXML struct {
	XMLName xml.Name    `xml:"map"`
	Entries []prefEntry `xml:",any"`
}
type prefEntry struct {
	XMLName xml.Name
	Name    string   `xml:"name,attr"`
	Value   string   `xml:"value,attr,omitempty"`
	Text    string   `xml:",chardata"`
	Items   []string `xml:"string"`
}

func parsePrefs(data []byte) (map[string]Preference, error) {
	var root prefXML
	if err := xml.Unmarshal(data, &root); err != nil {
		return nil, err
	}
	if root.XMLName.Local != "map" {
		return nil, errors.New("preferences root is not a map")
	}
	out := map[string]Preference{}
	for _, entry := range root.Entries {
		if entry.Name == "" {
			return nil, errors.New("preference without name")
		}
		if _, exists := out[entry.Name]; exists {
			return nil, errors.New("duplicate preference")
		}
		kind := entry.XMLName.Local
		var value any
		var err error
		switch kind {
		case "string":
			value = entry.Text
		case "boolean":
			value, err = strconv.ParseBool(entry.Value)
		case "int", "long":
			var n int64
			n, err = strconv.ParseInt(entry.Value, 10, 64)
			value = json.Number(strconv.FormatInt(n, 10))
		case "float":
			var n float64
			n, err = strconv.ParseFloat(entry.Value, 64)
			value = n
		case "set":
			value = entry.Items
		default:
			return nil, errors.New("unknown preference type")
		}
		if err != nil {
			return nil, err
		}
		out[entry.Name] = Preference{Type: kind, Value: value}
	}
	return out, nil
}

func editPrefs(data []byte, changes map[string]Preference) ([]byte, error) {
	var root prefXML
	if err := xml.Unmarshal(data, &root); err != nil {
		return nil, err
	}
	seen := map[string]bool{}
	for i := range root.Entries {
		if p, ok := changes[root.Entries[i].Name]; ok {
			e, err := encodePref(root.Entries[i].Name, p)
			if err != nil {
				return nil, err
			}
			root.Entries[i] = e
			seen[e.Name] = true
		}
	}
	for name, p := range changes {
		if !seen[name] {
			e, err := encodePref(name, p)
			if err != nil {
				return nil, err
			}
			root.Entries = append(root.Entries, e)
		}
	}
	body, err := xml.MarshalIndent(root, "", "    ")
	if err != nil {
		return nil, err
	}
	return append(append([]byte(xml.Header), body...), '\n'), nil
}

func encodePref(name string, p Preference) (prefEntry, error) {
	if preferenceTypes[name] != p.Type {
		return prefEntry{}, errors.New("unsupported preference type/key")
	}
	e := prefEntry{XMLName: xml.Name{Local: p.Type}, Name: name}
	switch p.Type {
	case "string":
		s, ok := p.Value.(string)
		if !ok {
			return e, errors.New("string preference required")
		}
		e.Text = s
	case "boolean":
		v, ok := p.Value.(bool)
		if !ok {
			return e, errors.New("boolean preference required")
		}
		e.Value = strconv.FormatBool(v)
	default:
		return e, errors.New("unsupported preference")
	}
	return e, nil
}

func same(a, b any) bool {
	aa, _ := json.Marshal(a)
	bb, _ := json.Marshal(b)
	return bytes.Equal(aa, bb)
}
