v1.2.0-ru (2026-12-09)
- Переход к следующей главе: в конце главы плагин сам открывает следующую главу того же тайтла, по номеру, а не по имени файла (настройка «Следующая глава»: сразу / спрашивать / никогда).
- Обложки кэшируются на диск (.apikomic/thumbs), поэтому возврат на страницу результатов больше не скачивает их заново.
- Библиотека проверяется одним проходом по папке вместо повторного сканирования на каждую главу: «Скачать все главы» на длинном тайтле больше не тормозит.
- Обложки в памяти ограничены 60 штуками — длинный список результатов не съедает RAM.
- Русский интерфейс: все меню, диалоги и сообщения переведены (переключатель «Язык плагина»).
- Крупный интерфейс под 6″ экран: настройка «Размер интерфейса» (обычный/крупный/очень крупный).
- Профиль для Paperwhite 3 одним нажатием: 2 параллельные загрузки, экономия трафика, история из 10 комиксов.
- Новый источник Com-X: поиск с обложками и постраничной выдачей, каталог, главы и страницы.
- Исправлено сохранение глав, у которых id содержит «/»: файл больше не пытается лечь в несуществующую папку (ошибка «no such file or directory»).
- Новые скачивания называются латиницей и коротко (настройка «Имена файлов»: латиница / как в источнике).
- Имена файлов чистятся по байтам (а не по локали), длина ограничена в байтах, а если файловая система всё равно откажется от кириллицы — имя один раз переписывается латиницей.
- Свои сайты: мастер «Добавить сайт…» проверяет адрес и подключает сайты на теме Madara.
- Источники: оставлены MangaDex (по умолчанию русские главы), Com-X и свои сайты; убраны Atsumaru, Chikari, ManhwaWeb, nhentai и Internet Archive.
- Удалённые сайты хранятся в .apikomic/sites и не пропадают при обновлении плагина.
- Разбор страниц больше не зависит от локали: текст названий не теряет буквы (например, «Р») и не рвётся посередине символа.
- Ошибка записи файла теперь называется своим именем: если главу не удалось переименовать из .part, плагин так и пишет, а не отдаёт несуществующий путь.
- Пометка «есть изображения неподдерживаемого формата» ставится только после того, как глава действительно сохранена.
- Шаблон нового источника (sources/_template.lua) использует переводчик плагина, поэтому его подписи тоже переводятся.

v1.1.6-2 (2026-11-23)
- Chikari: lots of manga, manhwa and manhua, in English.
- ManhwaWeb: lots of manhwa, manga and manhua, in Spanish.
- Settings shows the plugin version; tap it to see this changelog.

v1.1.6 (2026-11-23)
- Atsumaru (no AVIF support: see "Pages KOReader can't show" in the README).
- Warning before downloading pages KOReader can't show (AVIF, HEIC, JPEG XL).
- Library covers show progress bars, ✓ badges and chapter counts. Collections look like a pile.
- Add comics to KOReader's own collections.
- Adult content notice moved to a banner at the top.
- Easier _template.lua, and potential_sources.md.

v1.1.3 (2026-11-06)
- Download queue, parallel page downloads, stays awake while downloading.
- Library grouped by title, with read markers, collections and sorting.

v1.0.1a (2026-11-06)
- ZenOS icon fix.

v1.0.0 (2026-11-06)
- First release: MangaDex, Internet Archive and nhentai, library, history, bookmarks, parental controls, Panels+ and ZenOS support.
