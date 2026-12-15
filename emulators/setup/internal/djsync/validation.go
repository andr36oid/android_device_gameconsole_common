package djsync

import (
	"encoding/json"
	"errors"
	"fmt"
	"strconv"
)

// These domains come from the tested Room schemas, not SQLite coercion rules.
func validateCell(table, name string, value any) error {
	spec := tables[table]
	if value == nil {
		if spec.Defaults[name] != nil {
			return errors.New("null in required column")
		}
		return nil
	}
	numeric := false
	switch spec.Defaults[name].(type) {
	case int64:
		numeric = true
	}
	switch name {
	case "color_theme", "attached_platform_id", "custom_player_id", "last_played_timestamp", "playable_item_id", "platform_id", "player_id":
		numeric = true
	}
	if !numeric {
		text, ok := value.(string)
		if !ok {
			return errors.New("text column requires text")
		}
		if _, err := literal(text); err != nil {
			return err
		}
		if name == "player_id_list" || name == "items_sync_tree_uri_list" {
			var list []json.RawMessage
			if json.Unmarshal([]byte(text), &list) != nil || list == nil {
				return errors.New("invalid list column")
			}
			for _, item := range list {
				if name == "player_id_list" {
					var id int64
					if json.Unmarshal(item, &id) != nil || id <= 0 {
						return errors.New("invalid player list")
					}
				} else {
					var uri string
					if json.Unmarshal(item, &uri) != nil {
						return errors.New("invalid source URI list")
					}
				}
			}
		}
		return nil
	}
	literal, err := literal(value)
	if err != nil {
		return err
	}
	n, err := strconv.ParseInt(literal, 10, 64)
	if err != nil {
		return errors.New("integer column requires integer")
	}
	switch name {
	case "is_favorite", "is_visible", "do_scrape_name", "use_custom_player", "kill_package_processes":
		if n != 0 && n != 1 {
			return errors.New("invalid boolean column")
		}
	case "player", "playable_item_type":
		if n != 1 && n != 2 {
			return errors.New("unsupported item kind")
		}
	case "event":
		if n != 1 && n != 2 {
			return errors.New("unsupported event kind")
		}
	case "color_theme":
		if n < -2147483648 || n > 4294967295 {
			return errors.New("invalid color")
		}
	default:
		if n < 0 {
			return errors.New("negative counter or reference")
		}
	}
	return nil
}

func supportedWidget(kind any) bool {
	return kind == "app_shortcut" || kind == "pin_and_play" || kind == "image_block"
}

func validateSnapshotChanges(r *Request, s *Snapshot) error {
	for _, c := range r.Changes {
		var old map[string]any
		for _, row := range s.Tables[c.Table] {
			if fmt.Sprint(row["id"]) == fmt.Sprint(c.ID) {
				old = row
				break
			}
		}
		if c.Insert && old != nil {
			return errors.New("insert identity already exists")
		}
		if !c.Insert && old == nil {
			return errors.New("record disappeared")
		}
		if c.Table == "WidgetInstanceEntity" {
			if old != nil && !supportedWidget(old["widget_id"]) {
				return errors.New("unsupported widget must remain untouched")
			}
			kind, changed := c.After["widget_id"]
			if !changed && old != nil {
				kind = old["widget_id"]
			}
			if !supportedWidget(kind) {
				return errors.New("unsupported widget kind")
			}
		}
		if c.Table == "PlayableItemEntity" && old != nil && fmt.Sprint(old["playable_item_type"]) != "1" && fmt.Sprint(old["playable_item_type"]) != "2" {
			return errors.New("template item must remain untouched")
		}
	}
	return nil
}
