package main

import (
	"bytes"
	"encoding/xml"
	"errors"
	"io"
	"sort"
	"strings"
)

// Parse for identity and byte offsets only. EmulationStation distinguishes
// literal indentation from escaped whitespace; encoding the original tokens or
// structs also changes namespace declarations and destroys that distinction.
type contentXMLField struct {
	start, end int
	text       string
}
type contentXMLSystem struct {
	start, end int
	fields     map[string]contentXMLField
}
type contentXMLPatch struct {
	start, end int
	text       string
}

func contentSystemSpans(data []byte) ([]contentXMLSystem, error) {
	d := xml.NewDecoder(bytes.NewReader(data))
	depth, roots := 0, 0
	var systems []contentXMLSystem
	var current *contentXMLSystem
	var fieldName string
	var field contentXMLField
	var text strings.Builder
	for {
		before := int(d.InputOffset())
		token, err := d.Token()
		if err == io.EOF {
			if depth != 0 || roots != 1 {
				return nil, errors.New("incomplete ES systems XML")
			}
			return systems, nil
		}
		if err != nil {
			return nil, err
		}
		switch t := token.(type) {
		case xml.StartElement:
			if fieldName != "" {
				return nil, errors.New("nested ES system field")
			}
			depth++
			if depth == 1 {
				roots++
				if roots != 1 || t.Name.Local != "systemList" {
					return nil, errors.New("invalid ES systems root")
				}
			}
			if depth == 2 && t.Name.Local == "system" {
				current = &contentXMLSystem{start: before, fields: map[string]contentXMLField{}}
			}
			if depth == 3 && current != nil {
				switch t.Name.Local {
				case "name", "path", "command":
					fieldName = t.Name.Local
					if _, exists := current.fields[fieldName]; exists {
						return nil, errors.New("duplicate ES system field")
					}
					field = contentXMLField{start: int(d.InputOffset())}
					text.Reset()
				}
			}
		case xml.CharData:
			if current != nil && fieldName != "" {
				text.Write(t)
			} else if depth == 0 && strings.TrimSpace(string(t)) != "" {
				return nil, errors.New("text outside ES systems root")
			}
		case xml.EndElement:
			if depth == 3 && current != nil && fieldName != "" {
				field.end, field.text = before, text.String()
				current.fields[fieldName] = field
				fieldName = ""
			}
			if depth == 2 && current != nil {
				current.end = int(d.InputOffset())
				systems = append(systems, *current)
				current = nil
			}
			depth--
		}
	}
}

func contentPatchXML(data []byte, patches []contentXMLPatch) ([]byte, error) {
	sort.Slice(patches, func(i, j int) bool { return patches[i].start < patches[j].start })
	var out bytes.Buffer
	at := 0
	for _, patch := range patches {
		if patch.start < at || patch.end < patch.start || patch.end > len(data) {
			return nil, errors.New("overlapping ES XML edits")
		}
		out.Write(data[at:patch.start])
		if err := xml.EscapeText(&out, []byte(patch.text)); err != nil {
			return nil, err
		}
		at = patch.end
	}
	out.Write(data[at:])
	return out.Bytes(), nil
}
