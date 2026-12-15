package djsync

const LibraryHash = "f60f1e7298a328e7aef8f70a5a947a3a"
const WidgetHash = "109bd0715490395b90a901417c367810"

type tableSpec struct {
	DB       string
	Columns  []string
	Mutable  map[string]bool
	Defaults map[string]any
}

var tables = map[string]tableSpec{
	"EventEntity":                        {DB: "library", Columns: []string{"id", "event", "timestamp", "playable_item_id", "platform_id", "player_id", "parcelable", "extra"}, Mutable: map[string]bool{"event": true, "platform_id": true, "playable_item_id": true, "player_id": true, "timestamp": true}, Defaults: map[string]any{"event": int64(0), "timestamp": int64(0), "playable_item_id": nil, "platform_id": nil, "player_id": nil, "parcelable": nil, "extra": ""}},
	"PlatformEntity":                     {DB: "library", Columns: []string{"id", "unique_id", "name", "shortname", "description", "is_visible", "scrape_preview_media", "wallpaper_path", "thumbnail_path", "color_theme", "color_on_theme", "accept_filename_regex", "default_player_id", "player_id_list", "scraper_source_list", "box_art_aspect_ratio_id", "use_custom_box_art_aspect_ratio", "custom_box_art_aspect_ratio", "screen_aspect_ratio_id", "use_custom_screen_aspect_ratio", "custom_screen_aspect_ratio", "items_sync_tree_uri_list", "retro_achievements_console_id_list", "extra"}, Mutable: map[string]bool{"accept_filename_regex": true, "color_theme": true, "default_player_id": true, "description": true, "is_visible": true, "items_sync_tree_uri_list": true, "name": true, "player_id_list": true, "shortname": true, "thumbnail_path": true, "unique_id": true, "wallpaper_path": true}, Defaults: map[string]any{"unique_id": nil, "name": "", "shortname": "", "description": nil, "is_visible": int64(1), "scrape_preview_media": int64(0), "wallpaper_path": nil, "thumbnail_path": nil, "color_theme": nil, "color_on_theme": nil, "accept_filename_regex": ".*", "default_player_id": int64(0), "player_id_list": "[]", "scraper_source_list": "[]", "box_art_aspect_ratio_id": int64(0), "use_custom_box_art_aspect_ratio": int64(0), "custom_box_art_aspect_ratio": nil, "screen_aspect_ratio_id": int64(0), "use_custom_screen_aspect_ratio": int64(0), "custom_screen_aspect_ratio": nil, "items_sync_tree_uri_list": "[]", "retro_achievements_console_id_list": "[]", "extra": ""}},
	"PlayableItemEntity":                 {DB: "library", Columns: []string{"id", "is_singleton_disjoint_set", "use_disjoint_set_primary_playable_item", "disjoint_set_primary_playable_item_id", "playable_item_type", "name", "do_scrape_name", "description", "scraper_keyword_list", "scrape_scraper_keywords", "is_favorite", "is_searchable", "is_visible", "preview_media_path", "attached_platform_id", "uri", "sync_tree_uri", "md5", "activity_component_string", "use_custom_player", "custom_player_id", "play_count", "last_played_timestamp", "added_date_timestamp", "extra"}, Mutable: map[string]bool{"activity_component_string": true, "added_date_timestamp": true, "attached_platform_id": true, "custom_player_id": true, "description": true, "do_scrape_name": true, "is_favorite": true, "is_visible": true, "last_played_timestamp": true, "name": true, "play_count": true, "playable_item_type": true, "preview_media_path": true, "sync_tree_uri": true, "uri": true, "use_custom_player": true}, Defaults: map[string]any{"is_singleton_disjoint_set": int64(1), "use_disjoint_set_primary_playable_item": int64(0), "disjoint_set_primary_playable_item_id": nil, "playable_item_type": int64(1), "name": "", "do_scrape_name": int64(1), "description": nil, "scraper_keyword_list": "[]", "scrape_scraper_keywords": int64(1), "is_favorite": int64(0), "is_searchable": int64(1), "is_visible": int64(1), "preview_media_path": nil, "attached_platform_id": nil, "uri": "", "sync_tree_uri": "", "md5": "", "activity_component_string": nil, "use_custom_player": int64(0), "custom_player_id": nil, "play_count": int64(0), "last_played_timestamp": nil, "added_date_timestamp": int64(0), "extra": ""}},
	"PlayableItemToGenrePairEntity":      {DB: "library", Columns: []string{"id", "playable_item_id", "genre_id", "extra"}, Mutable: map[string]bool{"genre_id": true, "playable_item_id": true}, Defaults: map[string]any{"playable_item_id": int64(0), "genre_id": "", "extra": ""}},
	"PlayerEntity":                       {DB: "library", Columns: []string{"id", "unique_id", "player", "name", "description", "am_start_arguments", "kill_package_processes", "kill_package_processes_warning", "accepted_filename_regex", "extra"}, Mutable: map[string]bool{"accepted_filename_regex": true, "am_start_arguments": true, "description": true, "kill_package_processes": true, "name": true, "player": true, "unique_id": true}, Defaults: map[string]any{"unique_id": nil, "player": int64(1), "name": "", "description": nil, "am_start_arguments": "", "kill_package_processes": int64(0), "kill_package_processes_warning": int64(0), "accepted_filename_regex": ".*", "extra": ""}},
	"AppShortcutWidgetInstanceEntity":    {DB: "widgets", Columns: []string{"id", "resolve_info_string_id", "alternative_image_path", "last_update_timestamp"}, Mutable: map[string]bool{"last_update_timestamp": true, "resolve_info_string_id": true}, Defaults: map[string]any{"resolve_info_string_id": nil, "alternative_image_path": nil, "last_update_timestamp": int64(0)}},
	"ChecklistWidgetChecklistItemEntity": {DB: "widgets", Columns: []string{"id", "attached_widget_instance_id", "title", "checked", "playable_item_id", "platform_id", "player_id", "parcelable", "extra"}, Mutable: map[string]bool{}, Defaults: map[string]any{"attached_widget_instance_id": int64(0), "title": "", "checked": int64(0), "playable_item_id": nil, "platform_id": nil, "player_id": nil, "parcelable": nil, "extra": ""}},
	"ChecklistWidgetInstanceEntity":      {DB: "widgets", Columns: []string{"id", "title"}, Mutable: map[string]bool{}, Defaults: map[string]any{"title": ""}},
	"ImageBlockWidgetInstanceEntity":     {DB: "widgets", Columns: []string{"id", "image_path", "last_update_timestamp"}, Mutable: map[string]bool{"image_path": true, "last_update_timestamp": true}, Defaults: map[string]any{"image_path": nil, "last_update_timestamp": int64(0)}},
	"PinAndPlayWidgetInstanceEntity":     {DB: "widgets", Columns: []string{"id", "playable_item_id", "alternative_image_path", "last_update_timestamp"}, Mutable: map[string]bool{"last_update_timestamp": true, "playable_item_id": true}, Defaults: map[string]any{"playable_item_id": nil, "alternative_image_path": nil, "last_update_timestamp": int64(0)}},
	"PlaylistWidgetInstanceEntity":       {DB: "widgets", Columns: []string{"id", "whitelisted_keyword_list", "blacklisted_keyword_list", "whitelisted_platform_id_list", "blacklisted_platform_id_list", "whitelisted_playable_item_id_list", "blacklisted_playable_item_id_list"}, Mutable: map[string]bool{}, Defaults: map[string]any{"whitelisted_keyword_list": "", "blacklisted_keyword_list": "", "whitelisted_platform_id_list": "", "blacklisted_platform_id_list": "", "whitelisted_playable_item_id_list": "", "blacklisted_playable_item_id_list": ""}},
	"RSSWidgetInstanceEntity":            {DB: "widgets", Columns: []string{"id", "url", "last_update_timestamp"}, Mutable: map[string]bool{}, Defaults: map[string]any{"url": nil, "last_update_timestamp": int64(0)}},
	"WidgetInstanceEntity":               {DB: "widgets", Columns: []string{"id", "widget_id", "widget_instance_id", "added_date_timestamp", "position"}, Mutable: map[string]bool{"added_date_timestamp": true, "position": true, "widget_id": true, "widget_instance_id": true}, Defaults: map[string]any{"widget_id": "", "widget_instance_id": int64(0), "added_date_timestamp": int64(0), "position": int64(0)}},
}

var preferenceTypes = map[string]string{
	"make_button_sound":    "boolean",
	"use_apps_page":        "boolean",
	"use_widgets_page":     "boolean",
	"use_24_hour_clock":    "boolean",
	"detail_view_on_click": "boolean",
	"kiosk_mode":           "boolean",
	"display_shortname_in_platforms_page_subtitle": "boolean",
	"hide_game_titles":          "boolean",
	"square_playable_item_art":  "boolean",
	"hide_platforms_page_title": "boolean",
	"exit_app":                  "boolean",
	"home_page_id":              "string",
	"apps_state":                "string",
}
