# Проверка жизненного цикла «Моментов»

При `MomentsFeature.isEnabled = false` в `ClipsRepository.swift` проверить вкладку
«Чаты», отсутствие запросов ленты при запуске и в профиле, отсутствие ножниц
в плеере. Старые сообщения и ссылки на моменты не должны запускать плеер.
Для ручной проверки самой ленты включить флаг и пересобрать приложение.

`bash sloosh-iOS/Tests/run-clip-playback-tests.sh` — автономные Swift-тесты
политики доступа, поколения сессии и арбитража плееров. Запускаются в macOS CI
перед сборкой iOS; не требуют симулятора, API-ключа или сети. Арбитраж тестируется
с минимальным владельцем вместо AVPlayer: эти тесты не заменяют проверку звука
и SwiftUI lifecycle на устройстве. Помимо 32 базовых состояний проверяются
4096 сочетаний presentation/lifecycle: комментарии сами по себе не блокируют
видео и сохраняют поколение сессии; все остальные ограничения сохраняются.

## Очередь и кэш моментов

- В ленте с четырьмя и более сценами остановиться на последней и перезапустить
  приложение. Сохранённая сцена должна открыться первой. Свайпами вверх можно
  пройти все остальные. Заголовок «Моменты» не открывает меню. В профиле
  проверить исходный порядок подборки. Быстро пролистать несколько карточек
  и вернуться из полноэкранного фильма. Только остановившаяся страница
  должна получить плеер, без повторных запусков при изменении геометрии.
- Во время просмотра открыть Пункт управления. Ожидается неподвижный кадр без
  звука. После закрытия проверить продолжение без нового `start` и перехода к постеру.
  Повторить с ручной паузой, затем свернуть приложение и проверить освобождение плеера.
- При отказе основного потока во время просмотра проверить попытку `freshPrimary`
  до перехода на резервный. На резервном проверить сцену примерно на 08:20
  «Доктора Стрэнджа» и звук на границах сегментов. При отсутствии чистой копии
  ожидается тишина на длительность заблокированного фрагмента.

- На Wi-Fi открыть главную и подождать пару секунд. При переходе в ленту
  первая карточка может использовать готовую ссылку. На главной звука нет.
- Обновить список рекомендаций и перелистнуть на следующую страницу.
  Сравнить ID в записях `prewarm` и `start`. Если подготовка успела завершиться,
  ожидается `prepared=true`. Быстрый свайп назад и отмена жеста не должны
  менять позицию текущей сцены или запускать второй звук.
- Посмотреть сцену несколько секунд, выйти из вкладки и вернуться.
  Проверить продолжение с сохранённой позиции. Для повторных обращений
  к тем же фрагментам основного потока возможны `playlist hit` и `segment hit`.
  Резервный поток всегда проходит проверку и не использует этот кэш.
- Проверить очистку кэша в настройках, смену аккаунта, энергосбережение
  и экономию трафика. После сворачивания не должно быть нового воспроизведения.

## Регрессии для проверки на iPhone

1. Холодный запуск → не открывать «Моменты» → дождаться загрузки ленты →
   свернуть/развернуть приложение. Нет звука моментов.
2. Открыть «Моменты» на медленной сети и сразу уйти на другую вкладку.
   После завершения резолвинга/буферизации звук не появляется.
3. Многократно переключить «Моменты» ↔ Главная/Поиск/Продолжить/Профиль.
   Моменты звучат только на своей вкладке; одновременно звучит не больше одного.
4. Из ленты открыть фильм в основном плеере; сменить качество/серию, свернуть
   и вернуть приложение. Звук только фильма. После его закрытия и окончания
   очистки момент возобновляется только при возвращении к видимой ленте.
5. Открыть детали, профиль автора, мессенджер и отправку другу из ленты.
   Под ними нет воспроизведения момента; после закрытия — возврат к сохранённой
   позиции. Отменить интерактивный жест возврата: пока экран назначения открыт,
   момент не запускается.
   **Комментарии — исключение:** открыть/закрыть частичный шит комментариев
   (кнопкой и счётчиком). Видео продолжает играть над шитом с текущей позиции,
   без подмены размытым постером, пересоздания плеера или паузы. Ввод комментария
   и клавиатура не должны останавливать ролик. Из комментария перейти в профиль
   автора — воспроизведение останавливается. С открытыми комментариями свернуть
   приложение / сменить вкладку (если доступно) — звук прекращается. Повторить
   для модального момента, открытого из чата/профиля, и во время буферизации.
6. Из профиля и чата открыть момент в отдельном полноэкранном окне.
   Он играет независимо от выбранной вкладки; после закрытия — тишина.
   Повторить по цепочке «лента → профиль → момент» и «лента → чат → момент».
7. Поставить момент на паузу вручную; открыть/закрыть комментарии, перейти
   на другую вкладку и назад, свернуть/развернуть приложение. Пауза сохраняется,
   кнопка воспроизведения после возвращения работает.
8. Во время перемотки/смены качества уйти со страницы или открыть фильм.
   Поздний seek/KVO не должен запускать старый момент либо новый момент
   вместо него. Быстро вернуться к тому же моменту — старые callbacks игнорируются.
9. Включить автопереход и уйти с ленты у конца момента. Отложенный переход
   и события изменения геометрии не должны запускать звук вне ленты.
10. Удалить текущий момент или обновить ленту и сразу уйти. Завершение запроса
    не запускает следующий момент в фоне.

## Инварианты при изменениях

- Получение данных не даёт права воспроизведения.
- `onAppear` без выбранной вкладки не даёт права воспроизведения.
- Разблокировка основного плеера сама по себе не запускает ни одной ленты.
- Каждый экземпляр ленты имеет собственный координатор; общий фокус выдаёт
  право только одному из них.
- Отмена Task недостаточна: после `await` проверяются разрешение и поколение.
- Перед положительной скоростью AVPlayer проверяется право текущего владельца.

## Круглые действия на странице фильма / сериала

Ручная проверка на iPhone (не покрывается автономными Swift-тестами):

1. Вышедший фильм: под логотипом три круга «Скачать · Play · Избранное»;
   Боковые круги 52pt, Play 72pt, без подписи. Треугольник сдвинут на 2pt левее
   прежнего положения (центр без положительного offset). Повторить в landscape
   и на узком экране. Внутри треугольника виден реальный фон/изображение страницы,
   а не чёрная заливка или стекло; касание внутри выреза тоже открывает выбор.
   При нажатии прозрачность выреза сохраняется. Размер символа Play — 34pt.
   Боковые круги — плоская белая заливка 12% без стекла, размытия и обводки;
   загрузка обозначена стрелкой с нижней полочкой, а не просто стрелкой вниз.
   Навигационное сердце невышедших фильмов остаётся стеклянным и 44pt.
   Все три hero-действия используют plusLighter, как текстовые табы Главной:
   проверить тёмный и яркий цветной фон, прокрутку и смену backdrop. Круг Play
   имеет непрозрачность 85%, боковые символы — 72%, боковые заливки — 12%.
   Сравнить с предыдущей сборкой: боковые иконки чуть плотнее (65% → 72%),
   Play чуть прозрачнее (90% → 85%), боковые заливки не изменены;
   проверить читаемость сердечка, стрелки и состояний загрузки на разных фонах.
   Прозрачный вырез не должен заполняться цветом либо менять режим наложения;
   эффект не распространяется на tooltip, премьеру/таймер или навигационное стекло.
2. Play открывает прежний выбор источника/озвучки/качества, а не запускает
   произвольный поток. Для сериала проверить выбор сезона/эпизода и кнопки серий.
3. Сердце меняет состояние, показывает прежний toast, сохраняется при повторном
   открытии. В верхней панели нет дубликата. «Поделиться» доступно и после прокрутки;
   закреплённый логотип не перекрывает кнопки.
4. Начать загрузку: ожидание → кольцо прогресса → пауза → продолжение.
   Кольцо обновляется без переоткрытия страницы. Ошибка предлагает повтор;
   завершённая загрузка показывает галочку, удаление требует подтверждения.
   Отмена подтверждения сохраняет файл. Проверить фильм с externalIds вместо ids.
5. Невышедший фильм: нет Play/скачивания; осталась премьера либо прежний таймер
   Avengers. Сердце и отправка доступны сверху, в том числе после прокрутки.
6. Скелетон содержит три круга соответствующих размеров. С VoiceOver все действия
   имеют русские названия, загрузка сообщает состояние/проценты; видимого текста
   на Play нет. Повторить с увеличенным текстом и светлой системной темой:
   Details остаётся тёмным.

## Наложение текста и нейтральных иконок на меняющийся фон

`bash sloosh-iOS/Tests/run-backdrop-foreground-tests.sh` проверяет 60 вариантов
политики: светлая/тёмная тема, Increase Contrast, Reduce Transparency, сохранение
иерархии непрозрачности и обработка некорректных значений. Запускается на macOS CI,
не требует симулятора; не заменяет проверку читаемости и композитинга на iPhone.

Область применения, исключения и сценарии на устройстве:
[`docs/BACKDROP_FOREGROUND.md`](../../docs/BACKDROP_FOREGROUND.md).

После аудита иконок дополнительно проверить `info.circle` у эпизода и
неинтерактивный feedback многократной перемотки (иконка + секунды), в том числе
с Increase Contrast / Reduce Transparency. Принятые значения прозрачности/вырез плоской тройки Details не должны измениться.
Стеклянные кнопки теперь используют отдельный общий foreground-эффект (см. ниже).

## Иконки и подписи внутри стеклянных кнопок во всём приложении

`bash sloosh-iOS/Tests/run-glass-foreground-tests.sh` проверяет 64 комбинации
темы, accessibility-настроек, opt-out, disabled и инверсного цвета, отдельно
семантические tint-цвета и 4 реально отрендеренных foreground/background образца.
Проверяется, что цвет фона виден в символе, а пиксели вне символа не меняются.
Это не screenshot-тест нативного iOS Liquid Glass: его внешний вид и UIKit-табы
по-прежнему нужно проверить на iPhone по `docs/BACKDROP_FOREGROUND.md`.

## Messenger cleanup

`bash sloosh-iOS/Tests/run-messenger-search-tests.sh` runs 15 Foundation-only cases
against the shared query used by both the chat list and the new-message picker:
whitespace, Cyrillic/case-insensitive name search, tags with/without @, message
preview text, punctuation and empty-tag false positives.

Manual on-device checklist (not covered by the standalone query test):
- Chats replaces Moments and shows the unread count. Open a chat notification from Home and on cold launch.
- Bottom tab bar stays available on the chat list (guest/authenticated). Opening an
  individual conversation hides it; returning to the list restores it. Check both
  an existing conversation and a newly selected peer from compose. Preserve the
  user's global tab-bar minimize-on-scroll preference.
- Guest can switch tabs or sign in. The authenticated tab root shows compose without a back button.
- Open an existing conversation, back to list, switch tabs; all back controls
  use the same standard glass chevron, no platter morphing between unrelated actions.
- Long name, online/offline/typing status, light/dark theme, VoiceOver labels.
- Search with empty list, whitespace-only input, fast typing/clearing; opening and
  closing compose must not overwrite the main list's results or show stale results.
- Search results do not duplicate a matching existing conversation. Pull to refresh.
- Compose → choose a peer: sheet dismisses before chat is pushed; cancel changes nothing.
- Context-menu delete requires explicit confirmation explaining deletion for both
  participants; cancel leaves the chat intact. Test destructive flow only with test accounts.
- Existing send/reply/edit/reaction/retry/read/unread behavior and shared film/clip
  playback remain functional; no changes to message transport or player resolution.

## Overlay poster card blur (manual, iPhone)

- In overlay card style, check both title text and catalog logos, regular/compact
  density, bright/dark posters and light/dark appearance. Bottom blur is now 60pt
  at radius 4.5 (previously 72pt / 6); dark tint 0.82 and disabled halo are unchanged.
- Poster artwork should remain clearer higher up; title/logo and year/genre must
  stay legible. Classic cards, logo resolution/sizing, poster selection and header
  blur should be unchanged. CI does not visually validate the UIKit blur filter.

## Catalog artwork identity regression

The catalog-logo runner now compiles production Models.swift, identity policy,
URL sizing and catalog repository with only network/cache adapters stubbed (not
copied production algorithms). Tests cover colliding movie/TV numbers, typed and
KP override matches, old ambiguous proxy URLs, explicit/textless artwork, Russian
logo preference, coalescing, separate caches and missing-artwork fallback.

Manual: check «Одни из нас» in both card styles; logo mode on/off; fast scrolling
and repeated titles across shelves; no flash of another title's image. Confirm
correct curated logos, no-logo text-title fallback, textless poster fallback, offline
behavior, and reopening after old DTO/image caches exist. Backend artwork content
cannot be visually verified by fixtures; the typed server response still must be
correct. Existing numeric proxy cache entries are not reused by the new path.

### Textless poster regression

Logo mode must still request the established `/images/posters/:id/:size/textless`
route when no explicit textless artwork is present. Production-model tests cover
high/low quality, the existing ID formats, logos-off standard posters, missing IDs,
explicit/curated textless precedence, and keeping the unsafe **logo** proxy disabled.
On iPhone compare logo mode on/off in both card styles: title lettering baked into
ordinary posters should not reappear merely because the DTO lacks textless fields.
The actual server-provided artwork must still be checked visually.

## Catalog year/genre visibility

`showCatalogMetadata` defaults to true. In Settings → «Вид каталога», the compact
«Год и жанр» toggle follows the two layout pickers and «Логотипы».
The catalog tests compile the production `CatalogCaptionLayout`: caption height
stays stable, hidden metadata reallocates its full area to the logo/title, wide,
square and tall logos fit without distortion at narrow/regular widths and larger
Dynamic Type scales. Missing year/genre and text fallback are covered as policies.

On-device checklist (SwiftUI rendering is not covered by the policy tests):
- Both card styles × both densities × logos on/off × year/genre on/off.
- Settings preview and loading skeletons match actual caption height/visibility.
- Large logo fills the former title+year/genre area, no empty metadata stripe,
  no stretching/clipping of wide or tall logos and no grid jumps on toggle/load.
- Missing/failed/offline logo uses the text title, up to two lines when metadata
  is hidden; no duplicate title images or stale logos while scrolling.
- Missing year, missing genre, both missing; default visibility after upgrading
  and persistence after relaunch. Hidden metadata is absent from VoiceOver;
  image logos still announce the movie title. Larger Dynamic Type sizes.
- Verify on Home/search/detail shelves using shared MoviePosterCard. No changes
  to posters without text, logo identity, source/quality/player or overlay blur.

## Condensed catalog text titles

When `!showCatalogMetadata`, text titles use bundled Oswald-derived weight-600
uppercase Cyrillic/Latin text independently of `useLogosInCatalog`. This includes
text-only cards and missing/loading/error image logos. Two lines, adaptive scaling
inside the same caption; metadata-on text titles stay SF. Real image logos are
still controlled only by the logo preference. The SIL OFL license/provenance is in Resources/Fonts. No remote font service.
The catalog test runner registers the actual TTF via CoreText, checks glyphs and
app/XcodeGen declarations, then renders 45 actual SwiftUI captions with long and
short Cyrillic/Latin titles at narrow/normal widths and larger Dynamic Type scales.

Manual iPhone: compare next to real logos in both card styles and themes; failed
and offline image loads, long titles, Ё/Й, toggling logos/year+genre, VoiceOver (it
should announce the original title, not spell out uppercase lettering). Verify the
new font is actually present in the installed IPA. Other UI remains unchanged.

### Wordmark spacing and area fitting refinement

The same bundled font/scope remains. Layout now uses CoreText ink bounds rather
than Oswald's padded ascender/descender line box. It tries natural one/two-line
word breaks, grows/shrinks point size to the full caption without stretching,
uses -0.012em tracking and 0.07em real-ink line gaps. Readable ellipsis is reserved
for extreme overlong titles. A bounded cache avoids re-shaping unchanged labels.

Production tests cover short-title enlargement, width/scale responsiveness,
Cyrillic accents/descenders, compact gaps, preserving words, empty/zero geometry,
pathological truncation, and both measured + actual rendered use of caption space.
On iPhone compare «Медиум», «Мятеж», «Обитель мёртвых», «Библиотекари» and
«Магическая битва: Казнь»; verify no letter collisions/cropping, no stretched
letterforms, unchanged card height and logos; metadata-on SF titles remain untouched.

### Title style settings matrix

| Логотипы | Год и жанр | Title |
| --- | --- | --- |
| Off | Off | Condensed adaptive text wordmark |
| Off | On | Ordinary SF text |
| On | Off | Real image logo if available; wordmark while loading/missing/failed |
| On | On | Real image logo if available; ordinary SF fallback text |

Toggle both settings in classic and overlay cards, including offline/missing logos.
Year/genre visibility alone selects the text style; image requests, poster routes,
caption dimensions and actual logo selection must not change.

## Canonical brand artwork

CI runs `npm ci && npm test` in `tools/branding`: the main and Cinema launcher
icons must match the canonical `LogoText` SVG in light/dark/tinted appearances;
Settings previews must match their light icons. It checks actual pixels, opaque
1024×1024 output and clean source backgrounds. See `tools/branding/README.md` for
regeneration. On iPhone verify both icon choices, all three Home Screen appearances,
Settings previews, launch/auth/About branding, and unchanged Cyrillic/Glyph options.
iOS may cache launcher icons after an update; re-select the icon/restart if needed.

## Auth presentation (word reveal and atmospheric background)

`bash Tests/run-auth-presentation-tests.sh` runs on macOS CI. It tests production
word tokenization, original spaces/newlines/brand punctuation, staggered timing,
monotonic per-word focus, final visibility, actual CoreText/Canvas word frames at initial /
partial / full progress, narrow and larger text rendering, and actual background
frames at different phases (including restrained luminance).

Manual iPhone: first phrase and several transitions reveal by word with no layout
jumps, brief overlaps never flash the whole incoming phrase, brand accent remains,
notch/safe areas + Google button/error remain unchanged. Check small and large
phones, larger Dynamic Type, VoiceOver and Reduce Motion (static full phrase),
background/foreground, closing/reopening auth, low-power mode (static backdrop).
Only appearance changes; OAuth, API signatures, tokens and auth gating are untouched.

### Auth background smoothing / catalog font refinement

Auth hero phrases reuse the exact bundled catalog SemiBold. Button, errors,
captions and catalog settings are unchanged. Auth tests register the real font,
check Cyrillic/Ё/Й coverage, and render word reveal in narrow/larger layouts.

Backdrop uses smooth sampled Gaussian glows and cosine-feathered beams instead
of piecewise straight falloffs. A deterministic cached 64px neutral grain tile at
physical-pixel scale gently masks 8-bit banding inside the backdrop Canvas only.
No animated noise, extra background blur surfaces, text blur or palette redesign.
Tests cover falloffs, grain size/mean/strength and stable repeated render frames.
On iPhone inspect gradients at normal/reduced brightness (OLED banding may vary),
2×/3× devices, all animation phases and Reduce Motion/low-power static frames.

### Uppercase, equal-width auth rows

`AuthPhraseLayout` measures real CoreText glyph ink. Every row gets its own font
size to fill the same width (shorter row → larger font), with -0.018em tracking,
0.16em word spaces and a 0.016 × block-width real-ink line gap. Height-limited blocks
shrink together, retaining equal row widths; narrow screens / larger text can wrap
at natural word boundaries when this improves the smallest row's readability.
No horizontal/vertical glyph distortion, no font line-box padding, no truncation.

Auth now reserves a responsive hero area instead of a fixed 110pt minimum. Canvas
renders tagged CoreText word runs on explicit baselines with the original global
word timing/blur/opacity. The original sentence remains the accessibility label.
A bounded layout cache avoids re-shaping on animation frames. Background smoothing,
Google action, auth/security, logo safe area and supporting SF copy are unchanged.

Tests cover equal row ink widths, shorter-row enlargement, uppercase, all original
words/punctuation, Ё/Й/Д/Ц/Щ fit, compact actual gaps, narrow/height/Dynamic Type
matrices, global word indices after wrapping, and actual pixel-row widths/gaps.
On iPhone inspect all phrase transitions, especially the large «ЛЕГКО», 2×/3×
screens, small phones, larger text and error presentation. Keep the Google button
fully accessible; never solve headline sizing by stretching letters or moving
content under the notch.

### Auth hero backdrop blending and inline logo

Only neutral auth text uses the existing plusLighter foreground policy (normal
for increased contrast / Reduce Transparency). The canonical LogoText vector and
«-АЙ» suffix are a separate normal-blend sibling, retaining the exact theme accent.
Outgoing opacity/blur are applied per ink layer before blending, never to a parent
that would isolate neutral text from the real backdrop. All original word timing,
uppercase equal-width fitting, background, buttons and supporting copy remain.

`AuthInlineBrand` uses a CoreText run delegate to reserve a cap-height logo with
the canonical SVG aspect ratio. Real glyph bounds + attachment rectangles take part
in row fitting/reflow; no floating overlay or guessed replacement font. The logo
and suffix share the original word index, so they reveal as one unit. VoiceOver
keeps the original sentence. `Color.Resolved.cgColor` avoids the previous mistaken
sRGB-to-linear re-encoding of suffix colors, as well as avoiding additive yellowing.

The auth runner compiles the real LogoText imageset with actool into a temporary
macOS resource bundle. Pixel tests draw the actual asset (not a mock), verify logo
and suffix against a native accent swatch over a colored backdrop, and retain
normal/additive reference checks for neutral ink. Layout tests cover proportions,
attachment bounds, original word tags and equal row widths. Shared accessibility
policy tests cover read-only system traits without trying to mutate them.

On iPhone compare the header logo with both inline branded phrases across light
movement and cross-dissolves; check no yellow tint, no suffix collision, all rows
fit, and the logo/«-АЙ» reveal together. Other screens' logos/styles are unchanged.

### Livelier auth light field and screen polish

`AuthBackgroundMotion` samples five independent continuous native-gradient lights:
three broad palette fields and two tilted, elongated light washes. Shallow intensity
and radius breathing creates depth without particles, sharp lines or flashes. The
33-stop feathered falloff, fixed one-physical-pixel dither and readability vignette
remain. Redraw stays isolated in the background at 24 fps; there are no sensors,
large blurred textures or new network work. `AuthBackgroundClock` accumulates only
active animation time, freezing the current picture under Reduce Motion, Low Power,
inactive scene or disappearance, and resuming without resets/catch-up.

A short staged entrance affects header/action/captions only, never the approved
hero layout, inline wordmark, green ink or word reveal. The Google action starts
visible at 72% opacity; VoiceOver / Reduce Motion skip the entrance. Button press
feedback is shallower and respects Reduce Motion. Close has a 44pt touch target
with a Russian accessibility label. Google loading has one coherent spoken label,
and error text is grouped without a decorative warning-icon announcement.

Tests cover clock pause/resume, all pause-policy combinations, continuous motion
sampling, entrance/press policies and actual multi-phase background pixels:
brightness limits, per-frame continuity, visible motion within two seconds, dither
stability and wide layouts. Existing logo-color, reveal and equal-width suites
remain. Check the staged entrance and moving light on an iPhone too, including
Low Power, Reduce Motion, app background/foreground and a cancelled Google flow.

### Spoken brand-wordplay auth copy

`AuthPhraseCopy` holds six short entries, centered on the user's direction
«СЛЫШЬ, / ОЙ СЛУШ», plus two short conversational variations. The explicitly liked
«Осталось десять минут. / Ничего не ясно» and two established Latin-wordmark phrases
remain. Reflective captions such as «Не помню название. / Но помню сцену» are removed;
do not expand the list with unreviewed jokes or generic cinema observations.

`AuthInlineBrand.isAccentWord` distinguishes the standalone Cyrillic СЛУШ (including
surrounding punctuation) from СЛЫШЬ / СЛЫШ / СЛУШАЙ. Cyrillic СЛУШ remains real font
glyphs in the normal-blend exact-accent layer, not a Latin logo substitution. The
existing SLOOSH inline logo/suffix treatment is unchanged. Tests cover run tags,
word beats, absence of logo attachments, exact rendered green and neutral near
matches, alongside full-bank font/layout/rendering checks and rejected-copy guards.

Random opening, rotation, VoiceOver / Reduce Motion stability, reveal/hold timing,
background and approved equal-width uppercase presentation are unchanged. Copy
quality still needs editorial/user review; automated tests do not judge tone.

### Artwork consistency: posters, logos, favorites and admin edits

The catalog suite compiles the production `ArtworkOverrideStore`, typed identity,
DTO accessors, versioned asset URLs, catalog artwork cache and image request/failure
policies. It covers equal-number movie/TV isolation, legacy alias cleanup, full
snapshot replacement including null/empty, SSE root/field/multi-path patches,
field/record deletion, reset source keys, curator priority in both logo modes,
URL revisions preserving query parameters, typed textless/regular candidates,
cache invalidation, and request identity/backoff. The UI state uses both resolved
primary + fallback URLs, policy and revision as its identity; cancelled requests
are checked after network/decode before publishing. Only effective URLs are used
as decoded-image keys, so low/high quality results cannot poison raw aliases.

Textless posters remain supported via explicit DTO/curator paths or the existing
typed images endpoint. Numeric-only poster proxy guesses (and stale copies in
old list/favorites caches) are rejected: movie, TV and KP numbers are not one
namespace. While resolving a textless candidate, keep that title's known regular
poster, never another title's guessed image. Favorites refresh artwork from the
typed endpoint instead of permanently trusting a saved poster snapshot. Cell and
navigation-animation IDs include media type, without changing API/playback IDs.

Overrides store only canonical records, not synthetic numeric aliases. The durable
Firebase snapshot (including empty/null) is authoritative; backend is read fallback
when unavailable. No automatic upload of cached ghosts. SSE and local writes fence
older fetches; only real changes publish notifications and invalidate catalog cache.
Admin writes/reset use checked durable HTTP success before local publication; errors
are propagated, no false "all devices updated" toast. Backend cache refresh is
best-effort after durable success. No production database writes are performed by
the tests. Existing old ambiguous overrides need a proven KP match or re-saving
with a typed ID; they must not be guessed onto a same-number film/series.

On device verify Home/Search/Favorites/Details/Continue in both card styles and
logo modes, low/high quality switches, quick navigation/reused cells, missing images
and offline fallback, admin regular/textless/logo/backdrop edits, same-URL reselection,
reset and refresh on another device. Simulate failed admin writes and confirm the
sheet does not report success. Renderer/policy/compiler CI is not a device test or
a live Firebase/backend end-to-end validation.

### Theme switching, navigation gestures and dark modal isolation

- **Profile navigation state**: `showsSettings`, `showsDownloads` and `showsTierLists`
  in `ProfileView` must stay ephemeral (`@State`, never `@SceneStorage`) so a forced
  termination cannot re-push a stuck destination automatically when tapping the
  Profile tab.
- **Single full-width back recognizer**: `UINavigationController` configures
  `sloosh.fullWidthPop` gated strictly to its own gesture name, `viewControllers.count > 1`,
  `presentedViewController == nil` and `transitionCoordinator == nil`.
  `FullWidthSwipeBack` must not attach a second simultaneous pan recognizer calling
  SwiftUI `dismiss()`.
- **Downloads rows & menu performance**: `ToolbarSectionMenu` retains flexible layout
  and restored word/symbol content transitions (see device checks below); `DownloadArtworkView` decodes
  local posters off the main actor; `DownloadRowView` separates row tap from Share/download
  indicator buttons.
- **Theme-change efficiency**: `VariableBlurView` invokes `super.traitCollectionDidChange`,
  reuses cached gradient masks and honors `allowsDelayedHeals` (disabled on catalog poster
  cards); `ContentView` caches rendered circular tab-bar avatars across renders using
  explicit avatar instance identity and `String(avatarVersion)` (preserving
  `TierListPolicyTests` tab-tree identity contract).
- **Dark-isolated Details sheets**: `EpisodeDetailsSheet`, `SourceSelectionView`,
  `TrailerPlayerSheetView`, `ShareToFriendSheet`, `MovieSelectorSheet`,
  `WatchPartyFriendPickerSheet` and `MediaArtworkPickerSheet` explicitly enforce
  `.environment(\.colorScheme, .dark)` and `.preferredColorScheme(.dark)` (with glass
  presentation background on `EpisodeDetailsSheet`) so switching the OS to Light Mode
  never produces white sheets with invisible text.
- **Light-mode contrast**: `SourceSelectionView`, `QualitySelectionSheet`,
  `DownloadProgressBar` and `AdminDashboardView` pills adapt fill/placeholder colors to
  `.primary` / `.secondary` when shown outside forced dark isolation.

On device verify switching system Light ↔ Dark Appearance inside `DetailsView`
(open `EpisodeDetailsSheet`, source/quality sheets, trailer, share sheet) and
`DownloadsView` (open `ToolbarSectionMenu`, swipe/tap rows), force-quitting and
relaunching into the Profile tab, and opening Settings.

### Home/Profile: только системный верхний scroll-edge эффект

`python3 sloosh-iOS/Tests/test_gallery_native_edges.py` проверяет исходный контракт:
на Home и в Профиле сохранен `.scrollEdgeEffectStyle(.soft, for: .all)`, удалены
`HorizontalGalleryTopBlurOverlay`, состояние handover и его таймеры. Контракты
восстановления вертикальной позиции и непрерывных/отмененных горизонтальных
свайпов сохранены. Постерный blur, «Моменты» и эффект перемотки не менялись.
Это проверки исходников; сборку UIKit/SwiftUI проверяет полный iOS build в CI.

На устройстве проверить Home и Профиль в светлой/темной теме:

1. Прокрутить раздел B; перейти в A и оставить его наверху. Свайп A → B и обратно:
   сохраняются позиции, нет дополнительного кастомного верхнего слоя/затухания.
2. Отменить свайп на середине; поменять направление; быстро пройти несколько
   разделов; повторить переход через меню заголовка, в том числе в пустой раздел.
3. После смены фильтра/сортировки проверить сброс позиции, pull-to-refresh,
   вертикальную прокрутку, открытие Details и возврат.
4. Проверить момент включения **системного** верхнего эффекта: у галереи один общий
   вертикальный ScrollView, и он узнает целевую сохраненную позицию при commit
   категории. Удаление кастомной подложки не гарантирует мгновенного системного
   blur во время перетаскивания; тайминги iOS этими тестами не проверены.

### Анимации верхнего меню разделов

В `ToolbarSectionMenu` восстановлены только исторические content transitions:
`.numericText()` у названия/подписи и `.symbolEffect(.replace)` у иконки.
`.fixedSize()` не восстановлен; глобальная анимация меню и смена его identity
не добавлены. Остальные исправления переключения темы остаются на месте.
Исходный контракт проверяется `test_gallery_native_edges.py`, но не доказывает
отсутствие зависания UIKit или визуальную плавность.

На устройстве: свайп/отмена свайпа Home и Профиля, смена сортировки, выбор
категорий в Загрузках/Админ-панели; открыть меню, сменить системную тему,
закрыть меню и проверить прокрутку/навигацию. Повторить с Reduce Motion.

### Возврат прежних свайпов Home/Profile

По выбору пользователя восстановлены **точные исходники** HomeView, ProfileView и
HorizontalGallerySwipeAttachment из `26210f2` (состояние до PR #78, сборка 2627).
Удалены нативный горизонтальный пейджер, вложенные scroll roots, привязка владельца
панелей, измерительный padding и принудительное управление видимостью top effect
из PR #78–81. Их отдельный Swift test runner и тесты удалены вместе с реализацией;
остальные CI-проверки, включая playback, остаются на месте.

Возвращены прежний pan/spring, общий вертикальный ScrollView и сохранение позиций
категорий. Анимации заголовка из PR #77 остаются; временный верхний blur-слой,
удалённый в PR #76, **не** возвращается. Это откат взаимодействия, а не новый фикс
нативного blur; задержка его включения при переходе между разделами по-прежнему
может проявляться. Семь source-contract проверок не заменяют тестирование UIKit.

На устройстве повторить прежние сценарии выше: Home/Profile, смена категории
свайпом/через меню, отмена и быстрый повторный свайп, разные позиции прокрутки,
сортировка/фильтры/refresh, Details/возврат и анимация заголовка. Проверить обычный
верхний отступ без измерительного padding и отсутствие экспериментальных слоёв.

### Плавающий мини-плеер и анимации HUD плеера

- **Единая кнопка выхода (`TopBarView`)**: вместо пары «×» и «свернуть» используется
  круглая кнопка со стрелкой вниз (`chevron.down`, `20pt`, `.bold`): тап — свернуть
  в мини-плеер с возвратом портретной ориентации (`PlayerHostingController` +
  `AppDelegate.lockToPortrait`), долгое нажатие — меню с пунктом «Закрыть просмотр».
- **Изоляция лэйаута (`ContentView`)**: `FloatingMiniPlayerView` монтируется в `.overlay`
  и фиксируется в `containerSize`, чтобы миниатюра, боковая полка и сфера закрытия
  никогда не растягивали `TabView` и не сдвигали кнопки тулбара/таб-бара.
- **Свободный ресайз (`FloatingMiniPlayerView`)**: `MagnifyGesture` плавно меняет ширину
  окна в реальном времени от `164pt` до ширины экрана (`@AppStorage("miniPlayerWidth")`),
  пропорционально масштабируя верхний логотип (`MiniPlayerTopLogoView`), увеличенные
  кнопки Play/±10с (иконка Play строго по центру) и отступы прогресса.
- **HUD и прогресс**: затемнение появляется чистым `.opacity` без масштабирования;
  постоянная зелёная полоса удалена, внутри HUD — нейтральный белый капсульный прогресс
  с буфером и увеличенными отступами.
- **Боковая полка**: без обводок и лишних иконок звука — `Animatable`-модификаторы
  (`MiniPlayerStashVideoModifier`, `MiniPlayerStashGlassOverlayModifier`) синхронно
  размывают видео и проявляют Liquid Glass + стрелку (`30pt`) как при уходе в край,
  так и при возврате обратно.
- **Zero-copy Metal Genie (`MiniPlayerGenie.metal`, `MiniPlayerGenieView`)**:
  используется лёгкий неблокирующий `CAMetalLayer` (с ограничением `2` кадров в полёте GPU
  и `contentsScale <= 2.0`), предпрогретый `MTLRenderPipelineState`, прямой захват кадров
  `AVPlayerItemVideoOutput` → `CVMetalTextureCache` с обязательным `CVMetalTextureCacheFlush`
  и монотонной 32×44 сеткой без выворота треугольников и без артефактов `fwidth(sd)`.
  Геометрия остаётся строго плоской (`0.000` изгиба) до показа первого GPU-кадра,
  исключая резкий скачок перехода, а `didFinishSuctionClose` удерживает исходную
  карточку скрытой после завершения всасывания (0 вспышек). Сфера `×` поднята выше
  над таб-баром, выезжает снизу вверх в своём центре, окрашивается в красный Liquid Glass
  при захвате и магнитно слипается с горлышком видео (`lockBlend`).

- **Закрытие по кнопке `×` и бесшовное перетекание (морфинг) плеер ↔ мини-плеер**:
  кнопка `×` в углу мини-плеера закрывает карточку через `MiniPlayerLifecycleBlurModifier`
  с матовым Liquid Glass блюром (`22pt`), сжатием `1.0 -> 0.84` и растворением.
  Полноэкранный плеер и мини-плеер используют `MiniPlayerMorphCoordinator` (`MorphVideoView`
  на `AVPlayerLayer.self` с ожиданием `isReadyForDisplay` и единой геометрией
  `FloatingMiniPlayerGeometry`): после штатного поворота в портрет чёрный фон растворяется,
  а сам видеослой плавно масштабируется и скругляется прямо в целевой угол (без появления
  дублирующей карточки), и так же бесшовно вырастает обратно перед переворотом в альбом.

На устройстве проверить: бесшовное перетекание видеослоя без появления второго окна при
сворачивании и разворачивании (из любого угла и при любом размере), возврат в портрет,
закрытие с блюром по угловому `×`, отсутствие сдвигов тулбара/таб-бара, плавный старт Metal,
одинаково плавный блюр в боковой полке и красную сферу `×` со слиянием.
