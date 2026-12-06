Character tables from Open Chinese Convert (OpenCC),
https://github.com/BYVoid/OpenCC (data/dictionary), Apache License 2.0 (LICENSE).

- `TSCharacters.txt`: traditional → simplified Chinese characters.
- `JPShinjitaiCharacters.txt`: Japanese shinjitai (post-1946 forms) → traditional (kyūjitai).

`GlamScribe.Search.Fold` reads them at compile time to fold every variant of a
character to one form for search (`広`, `廣` and `广` all fold to `广`). Only
search uses them; the text we store and serve is never changed.
