# Campfire's frontend

The browser side of this app is Basecamp's [once-campfire](https://github.com/basecamp/once-campfire)
(MIT, Copyright (c) 37signals, LLC): its stylesheets, images, sounds, Stimulus controllers,
Turbo, Lexxy and WebSocket client, as the original app's precompiled assets (with its importmap) lay them
out at revision 90b3300 (the revision the shared verification seed is built from).
`script/build_assets.rb` copies them into `public/assets/` and writes `app/helpers/asset_paths.rb`.

`overrides/` replaces four modules, as Basecamp's Go and Rust ports do (same MIT license):

- `controllers/rooms_list_controller.js` (once-campfire-go): keeps a live direct-ping picker
  through sidebar refreshes;
- `controllers/copy_to_clipboard_controller.js` (once-campfire-rust): a `url` value made
  absolute in the browser, so a cached message's markup does not carry the request's host;
- `models/file_uploader.js` (once-campfire-rust): no CSRF token header (Fetch Metadata instead);
- `lib/autocomplete/base_autocomplete_handler.js` (once-campfire-rust): asks for JSON with an
  `Accept` header.
