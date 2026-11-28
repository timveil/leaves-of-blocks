# release_helpers.rb
# Helpers for the App Store release pipeline.
#
# Loaded from the Fastfile via the same Dir.pwd-resolved `require` pattern as
# Constants.rb / AIHelper.rb (require_relative breaks under fastlane's
# eval-based loader on Ruby 3.x+, and `load` re-runs the file on every
# fastlane pass which would emit "already initialized constant" warnings).
#
# Methods defined here run inside fastlane's lane context, so they can call
# fastlane actions (sh, UI, build_app, deliver, etc.) and other lanes
# directly — same as if they were defined inline in the Fastfile.
#
# ─────────────────────────────────────────────────────────────────────────────
# Logging conventions
# ─────────────────────────────────────────────────────────────────────────────
# These helpers run during release flows where the lane log is the only
# post-mortem when something goes wrong. Use the right severity so a quick
# scan distinguishes "still working" from "milestone passed" from "things
# going sideways":
#
#   UI.success     — a state-changing milestone the human cares about: a
#                    commit was made, a tag was pushed, the binary was
#                    delivered. Roughly one per major phase. Climactic, not
#                    "this method finished without throwing."
#
#   UI.message     — neutral progress and informational lines.
#
#   UI.important   — notable runtime state that's not an error but is worth
#                    flagging (e.g. "no commits derived from changelog",
#                    "carrying over manual [Unreleased] notes", AI fallback
#                    paths). Currently underused.
#
#   UI.error       — actual errors. The body of the post-failure recovery
#                    block in the `error do` hook MAY also use UI.error for
#                    visual cohesion with the error itself.
#
#   UI.user_error! — fatal: aborts the lane and triggers the `error do` hook.
#                    Use any time we want fastlane to stop with a tidy message.
#
# Format conventions:
#   "key: value"       static facts            (Current version: 2.0.3)
#   "from → to"        transitions             (Version bumped: 2.0.3 → 2.0.4)
#   "▸ Phase name"     step markers — only in _release_core, not helpers
#                      (helpers may be reused from other contexts later)
#
# Emoji policy:
#   - Helpers do NOT emit emoji. They run identically across both deploy
#     lanes; emoji decoration is noise inside a helper.
#   - The lane-level summary block at the end of _release_core uses emoji as
#     icons (📱 binary / 🏷️ tag / ⏳ waiting) — these encode meaning, not
#     decoration, and only run once per release.
#   - GameCenterClient's category emoji (🏁/🏆 + ＋/↺) are intentional and
#     out of scope for this convention — they encode action vs category.
# ─────────────────────────────────────────────────────────────────────────────

# Resolve a bump_type ("patch" / "minor" / "major" / "X.Y.Z") into a concrete
# version string. Rejects anything else with UI.user_error! so a typo or
# misnamed lane argument can't silently downgrade the marketing version
# (this is the bug class that hardcoded "2.0.0" got into the beta lane and
# went unnoticed across multiple releases).
SEMVER_REGEX = /\A\d+\.\d+\.\d+\z/.freeze

# Which version a release should ship.
#
# MARKETING_VERSION states the version under development, so with no bump_type
# a release ships exactly that. A bump_type is how you change train -- minor,
# major, or an explicit number -- and is applied to the current value.
#
# Pure so the rule can be tested without a project file; _release_core supplies
# the current version by reading one.
def _resolve_target_version(current:, bump_type:)
  return current if bump_type.nil? || bump_type.to_s.strip.empty?

  _resolve_bump(current: current, bump_type: bump_type)
end

def _resolve_bump(current:, bump_type:)
  parts = current.split('.').map(&:to_i)
  parts << 0 while parts.length < 3

  case bump_type
  when "patch"
    "#{parts[0]}.#{parts[1]}.#{parts[2] + 1}"
  when "minor"
    "#{parts[0]}.#{parts[1] + 1}.0"
  when "major"
    "#{parts[0] + 1}.0.0"
  when SEMVER_REGEX
    bump_type
  else
    FastlaneCore::UI.user_error!(
      "Invalid version bump '#{bump_type}'. Expected one of: " \
      "'patch', 'minor', 'major', or a semver string like '1.2.3'."
    )
  end
end

# Resolve the next build number from App Store Connect.
#
# App Store Connect is the only authority on which build numbers are already
# taken. The checked-in CURRENT_PROJECT_VERSION drifts out of step with it the
# moment a build is uploaded from another machine, a failed release run is
# undone with `git reset --hard`, or a bump lands on a branch that never
# merges. When it drifts low, the upload is rejected for a duplicate build
# number -- after the archive has already been built, which is the most
# expensive place in the pipeline to fail.
#
# Returns an Integer. Deliberately does NOT write to project.pbxproj: the value
# is handed to xcodebuild at archive time by app_store_build_app below, so the
# lanes leave a clean working tree and CURRENT_PROJECT_VERSION in the repo is
# no longer meaningful. ASC alone decides.
def next_build_number(api_key:)
  latest = latest_testflight_build_number(
    api_key: api_key,
    app_identifier: APP_IDENTIFIER,
    # Without this, the action hard-errors when the app has no builds at all
    # rather than falling back -- which would make a first upload impossible.
    initial_build_number: 0
  ).to_s.strip

  # This project uses a monotonically increasing integer scheme. A dotted or
  # otherwise non-integer value would be silently mangled by to_i ("1.2" -> 1),
  # producing a number that is very likely already taken.
  unless latest.match?(/\A\d+\z/)
    FastlaneCore::UI.user_error!(
      "App Store Connect returned a non-integer build number (#{latest.inspect}). " \
      "This project uses a monotonically increasing integer scheme -- investigate " \
      "before uploading."
    )
  end

  next_number = latest.to_i + 1
  FastlaneCore::UI.message("Build number: #{latest} on App Store Connect -> #{next_number}")
  next_number
end

# Archive for App Store distribution with the build number resolved from App
# Store Connect. Shared by every lane that produces an uploadable binary
# (`build`, `beta`, and `_release_core`), which previously repeated this call
# verbatim three times.
#
# The build number is passed as an xcodebuild setting override rather than
# written to disk. GENERATE_INFOPLIST_FILE is YES for this target, so
# CFBundleVersion in the archive is generated from CURRENT_PROJECT_VERSION --
# overriding it on the command line reaches the built product without touching
# the project file.
def app_store_build_app(api_key:, build_number: nil)
  build_number ||= next_build_number(api_key: api_key)

  build_app(
    project: XCODE_PROJECT,
    scheme: MAIN_SCHEME,
    export_method: EXPORT_METHOD,
    xcargs: "CURRENT_PROJECT_VERSION=#{build_number}",
    export_options: app_store_signing_options(api_key: api_key)
  )
end

# Bump MARKETING_VERSION directly via the xcodeproj gem.
# Works around `increment_version_number` failing under
# GENERATE_INFOPLIST_FILE=YES (it tries to update an Info.plist that doesn't
# exist as a file, aborts before persisting the project setting, and
# silently leaves the old version on the build).
# Locate a target's Release build configuration, failing with a readable
# message rather than a NoMethodError several lines later.
def release_build_configuration(target)
  config = target.build_configurations.find { |c| c.name == 'Release' }
  unless config
    available = target.build_configurations.map(&:name).join(', ')
    FastlaneCore::UI.user_error!(
      "Target '#{target.name}' has no 'Release' build configuration " \
      "(found: #{available.empty? ? 'none' : available}). The release flow reads " \
      "MARKETING_VERSION from Release and cannot continue without it."
    )
  end
  config
end

def bump_marketing_version(xcodeproj:, target_name:, version:)
  require 'xcodeproj'

  # Fastlane runs from fastlane/, so go up one level to reach the project.
  project_path = File.join(Dir.pwd, '..', xcodeproj)
  project = Xcodeproj::Project.open(project_path)

  target = project.targets.find { |t| t.name == target_name }
  FastlaneCore::UI.user_error!("Target '#{target_name}' not found") unless target

  current_version = release_build_configuration(target).build_settings['MARKETING_VERSION'] || '1.0.0'

  FastlaneCore::UI.message("Current version: #{current_version}")

  target.build_configurations.each do |config|
    config.build_settings['MARKETING_VERSION'] = version
  end
  project.save

  # Read the version back from a freshly opened project rather than trusting
  # the in-memory object. Everything downstream -- the archive, the App Store
  # submission, the git tag and the GitHub Release -- is named for `version`,
  # so a silent write failure here would ship a binary whose
  # CFBundleShortVersionString disagrees with its own tag.
  written = read_marketing_version(xcodeproj: xcodeproj, target_name: target_name)
  unless written == version
    FastlaneCore::UI.user_error!(
      "Version bump did not take: expected MARKETING_VERSION #{version}, " \
      "project now reports #{written.inspect}. Refusing to continue -- the tag " \
      "and the binary would not match."
    )
  end

  FastlaneCore::UI.message("Version bumped: #{current_version} → #{version}")
  version
end

# Read MARKETING_VERSION from the target's Release configuration.
def read_marketing_version(xcodeproj:, target_name:)
  require 'xcodeproj'

  project = Xcodeproj::Project.open(File.join(Dir.pwd, '..', xcodeproj))
  target = project.targets.find { |t| t.name == target_name }
  FastlaneCore::UI.user_error!("Target '#{target_name}' not found") unless target

  release_build_configuration(target).build_settings['MARKETING_VERSION']
end

# Calculate the new MARKETING_VERSION without applying it. Used pre-flight
# so we know the target version before mutating any disk state.
def calculate_new_version(xcodeproj:, target_name:, bump_type:)
  require 'xcodeproj'

  project_path = File.join(Dir.pwd, '..', xcodeproj)
  project = Xcodeproj::Project.open(project_path)

  target = project.targets.find { |t| t.name == target_name }
  FastlaneCore::UI.user_error!("Target '#{target_name}' not found") unless target

  current_version = release_build_configuration(target).build_settings['MARKETING_VERSION'] || '1.0.0'

  _resolve_bump(current: current_version, bump_type: bump_type)
end

# Extract bullet items from a single subsection of a CHANGELOG section.
def extract_items(content, header)
  pattern = /### #{header}\n((?:- .*\n?)*)/
  match = content.match(pattern)
  return [] unless match

  match[1].scan(/^- (.+)$/).flatten.map(&:strip).reject(&:empty?)
end

# Format a changelog subsection from a list of bullet items.
def format_changelog_section(header, items)
  return "" if items.empty?
  section = "\n### #{header}\n"
  items.each { |item| section += "- #{item}\n" }
  section
end

# Parse the body of the [Unreleased] section into a hash of
# { 'Added' => [items], 'Changed' => [items], 'Security' => [items], ... },
# preserving any non-standard subsections the maintainer added by hand.
# Returns an empty hash if [Unreleased] is missing or every subsection is
# empty. This is what powers the "manual notes get carried into the new
# release instead of silently dropped" behavior of update_changelog_from_commits.
def _parse_unreleased_subsections(changelog_content)
  # Match [Unreleased] body up to the next "## [" header, the link footer,
  # or EOF. The block is everything between the [Unreleased] header line
  # and the next top-level section.
  pattern = /## \[Unreleased\][^\n]*\n(.*?)(?=\n## \[|\n\[Unreleased\]:|\z)/m
  match = changelog_content.match(pattern)
  return {} unless match

  body = match[1]
  sections = {}

  # Each subsection is "### Header" followed by zero or more bullet lines,
  # ending at the next "### " or end-of-block.
  #
  # Anchored to line starts, and the header match stops at its own newline. An
  # earlier version used `### (\w+)\s*\n` with a `(?=\n### )` terminator: the
  # `\s*` swallowed the blank line after an EMPTY subsection, leaving the body
  # starting at the following "### " with no newline in front of it for the
  # lookahead to find. The next section's items were then attributed to the
  # empty one, and that section disappeared -- so a template [Unreleased] block
  # with an empty "### Added" above a populated "### Changed" reported the
  # changed items as added.
  body.scan(/^### (\w+)[^\n]*\n(.*?)(?=^### |\z)/m) do |header, items_block|
    bullets = items_block.scan(/^- (.+)$/).flatten.map(&:strip).reject(&:empty?)
    sections[header] = bullets unless bullets.empty?
  end

  sections
end

# How many entries [Unreleased] actually holds.
#
# extract_changelog_section counts lines, so a block of empty "### Added" /
# "### Changed" / "### Fixed" headers reads as a five-line section and passes
# any is-it-present check -- which is exactly how preflight reported
# "5 line(s) under [Unreleased]" across 26 commits that had authored nothing.
# Bullets are the only thing that counts.
def _unreleased_entry_count(content)
  _entry_total(_parse_unreleased_subsections(content))
end

# Bullets across every subsection of a parsed block.
def _entry_total(sections)
  (sections || {}).values.sum(&:length)
end

# Whether a release section should be derived from commit subjects.
#
# Only when the pull requests authored nothing (conventions/changelog.md).
# Deriving on top of authored entries described the same work twice: uniq!
# compares exact strings, so a hand-written "Play in seven languages" and a
# generated "Add French, Dutch and Korean localizations" both survived, and
# CI and test commits arrived as bullets no player could observe.
#
# Generation stays as the backstop for the section nobody wrote, so a release
# is never left with no notes at all.
def _derive_from_commits?(authored_sections)
  (authored_sections || {}).empty?
end

# Extract the body of one version's CHANGELOG section.
#
# A section runs from its "## [x.y.z]" heading to whichever comes first: the
# next "## [" heading, the "[Unreleased]:" link footer, or end of file. The
# footer matters -- without it the final section in the file swallows the whole
# link block, which then shows up verbatim in release notes.
#
# Returns the trimmed body, or nil when the section is absent or empty. Shared
# by generate_release_notes and publish_github_release so there is one
# definition of what a section is (conventions/shared-rule-single-source.md).
def extract_changelog_section(content, version)
  pattern = /## \[#{Regexp.escape(version)}\].*?\n(.*?)(?=\n## \[|\n\[Unreleased\]:|\z)/m
  match = content.match(pattern)
  return nil if match.nil? || match[1].strip.empty?

  match[1].strip
end

# The App Store locales this project ships, read from the .locales manifest.
#
# Shelling out to check-locales.sh rather than reading the manifest here: its
# format -- two columns, "-" for a side that does not ship yet -- is defined
# once, in the script CI holds every other locale registry to. A second reader
# would be a second definition to keep in step
# (conventions/shared-rule-single-source.md).
def shipped_store_locales(root: project_root('.locales'))
  require 'shellwords'

  unless root
    FastlaneCore::UI.user_error!("Could not locate .locales starting from #{Dir.pwd}")
  end

  script = File.join(root, 'scripts', 'check-locales.sh')
  output = `#{script.shellescape} --store 2>&1`

  unless $?.success?
    FastlaneCore::UI.user_error!("Could not read the shipped store locales:\n#{output.strip}")
  end

  output.split("\n").map(&:strip).reject(&:empty?)
end

# Generate App Store release notes from CHANGELOG.md, preferring AI prose
# when ANTHROPIC_API_KEY is configured and falling back to a template.
#
# Written to every locale the project ships, in that locale's own language.
#
# Two rules decide what lands, and both choose consistency over partial
# success, because the failure being guarded against is a listing quietly
# showing notes for a version the reader does not have:
#
#   * with no ANTHROPIC_API_KEY the template runs, and the template is English,
#     so every listing gets English. Deliberate: notes in the wrong language
#     still describe the right version.
#   * if generation fails for any one locale, every locale falls back to the
#     template together. A mix of languages across listings is worse than a
#     uniform fallback, and nothing is written until all of them succeed.
#
# `root` and `locales` are injectable so the fan-out can be tested without a
# real release; both default to the real thing.
def generate_release_notes(version:, root: project_root('CHANGELOG.md'), locales: nil)
  unless root
    FastlaneCore::UI.user_error!("Could not locate CHANGELOG.md starting from #{Dir.pwd}")
  end

  changelog_path = File.join(root, 'CHANGELOG.md')
  metadata_dir = File.join(root, 'fastlane', 'metadata')
  locales ||= shipped_store_locales(root: root)

  # Checked before anything is written, so a misconfigured manifest fails
  # whole rather than leaving some listings updated and others not.
  missing = locales.reject { |locale| File.directory?(File.join(metadata_dir, locale)) }
  if missing.any?
    FastlaneCore::UI.user_error!(
      ".locales declares #{missing.join(', ')}, but fastlane/metadata has no directory for " \
      "#{missing.length == 1 ? 'it' : 'them'}. Create the listing, or drop the locale from the manifest."
    )
  end

  unless File.exist?(changelog_path)
    FastlaneCore::UI.important("CHANGELOG.md not found, skipping release notes generation")
    return nil
  end

  content = File.read(changelog_path)

  # Try to find the section for this version, or fall back to [Unreleased].
  section_content = extract_changelog_section(content, version)
  section_content ||= extract_changelog_section(content, 'Unreleased')

  if section_content.nil?
    FastlaneCore::UI.important("No changelog entries found for version #{version}")
    return nil
  end

  # === AI PROSE GENERATION ATTEMPT ===
  #
  # The locale is handed to the generator rather than a language name, so
  # adding a locale needs no second registry mapping one to the other. The
  # model reads "de-DE" and "es-MX" as well as it reads "German" and "Spanish
  # (Mexico)", and a registry that has to be kept in step with .locales is the
  # thing scripts/check-locales.sh exists to make unnecessary.
  prose_by_locale = {}
  if AIHelper.available?
    FastlaneCore::UI.message("Attempting AI-generated release notes for #{locales.join(', ')}...")
    locales.each do |locale|
      prose_by_locale[locale] =
        AIHelper.generate_prose(changelog_section: section_content, version: version, locale: locale)
    end

    failed = prose_by_locale.select { |_, value| value.nil? || value.to_s.strip.empty? }.keys
    if failed.any?
      FastlaneCore::UI.important(
        "AI prose generation returned nothing for #{failed.join(', ')}; falling back to " \
        "the template for every locale so the listings stay consistent"
      )
      prose_by_locale = {}
    else
      FastlaneCore::UI.message("AI prose generation succeeded for every locale")
    end
  else
    FastlaneCore::UI.message("ANTHROPIC_API_KEY not set, using template-based release notes (English, every locale)")
  end

  prose = nil

  # === FALLBACK: Template-based generation ===
  if prose_by_locale.empty?
    added = extract_items(section_content, 'Added')
    changed = extract_items(section_content, 'Changed')
    fixed = extract_items(section_content, 'Fixed')
    improved = extract_items(section_content, 'Improved')

    sentences = []

    if added.any?
      sentences << "This update brings #{added.first.downcase}."
      if added.length > 1
        added[1..-1].each { |item| sentences << "We've also added #{item.downcase}." }
      end
    end

    all_improvements = changed + improved
    if all_improvements.any?
      all_improvements.each { |item| sentences << "We've improved #{item.downcase}." }
    end

    if fixed.any?
      sentences << "We've fixed #{fixed.first.downcase}."
      if fixed.length > 1
        fixed[1..-1].each { |item| sentences << "Also fixed: #{item.downcase}." }
      end
    end

    if sentences.empty?
      sentences << "This update includes various improvements and bug fixes."
    end

    sentences << ""
    sentences << "Thank you for playing Leaves of Blocks!"

    prose = sentences.join(" ").gsub("  ", " ").strip
    prose = prose.gsub("..", ".").gsub(". .", ".")

    # One English template, written to every listing. See the note above the
    # method: uniform beats stale, and beats a mix of languages.
    locales.each { |locale| prose_by_locale[locale] = prose }
  end

  # The App Store limit is 4000. The sentence marking the cut is English, so it
  # is added only to English listings -- ending Japanese prose with an English
  # closing is the mixing this method exists to avoid, and it would be strange
  # in the one place a reader is already being shown that something was cut.
  prose_by_locale.each do |locale, text|
    next unless text.length > 4000

    closing = locale.start_with?('en') ? "...\n\nThank you for playing Leaves of Blocks!" : "..."
    prose_by_locale[locale] = text[0..(3999 - closing.length)] + closing
  end

  prose_by_locale.each do |locale, text|
    File.write(File.join(metadata_dir, locale, 'release_notes.txt'), text)
  end

  FastlaneCore::UI.message("Release notes generated for #{locales.join(', ')}: #{version}")

  # Preview one language; printing all of them would bury the notes in
  # translations of themselves.
  preview = prose_by_locale[locales.first]
  FastlaneCore::UI.message("Preview (#{locales.first}):\n#{preview}")

  preview
end

# Update CHANGELOG.md with a new section for new_version, derived from git
# commits since the last tag. Uses AI categorization when available, falls
# back to conventional-commit regex parsing.
#
# Returns the new section's content on success, or `false` when no entries
# were derived (in which case the caller should skip release-notes
# generation and let the user enter them manually in App Store Connect).
def update_changelog_from_commits(new_version:)
  changelog_path = File.join(Dir.pwd, '..', 'CHANGELOG.md')

  unless File.exist?(changelog_path)
    FastlaneCore::UI.user_error!("CHANGELOG.md not found at #{changelog_path}")
  end
  content = File.read(changelog_path)

  # Manual notes the maintainer added under [Unreleased] are extracted up
  # front. They get carried into the new release section so they aren't
  # silently dropped when [Unreleased] is reset. Custom subsections like
  # Security or Improved are preserved verbatim.
  manual_sections = _parse_unreleased_subsections(content)
  if manual_sections.any?
    summary = manual_sections.transform_values(&:length)
    FastlaneCore::UI.important("Carrying over manual [Unreleased] entries: #{summary.inspect}")
  end

  last_tag = `git describe --tags --abbrev=0 2>/dev/null`.strip

  if last_tag.empty?
    FastlaneCore::UI.message("No previous tags found, using all commits")
    range = ""
  else
    FastlaneCore::UI.message("Finding commits since #{last_tag}")
    range = "#{last_tag}..HEAD"
  end

  commits = `git log #{range} --pretty=format:"%s"`.split("\n")
  FastlaneCore::UI.message("Found #{commits.length} commits to process")

  filtered_commits = commits.reject { |c| c.match?(/^chore: Release v/i) }
  FastlaneCore::UI.message("#{filtered_commits.length} commits after filtering release commits")

  # Authored entries are the release section, not a preface to a generated one
  # (conventions/changelog.md). Dropping the commits here rather than filtering
  # the results afterwards also means no tokens are spent asking for prose that
  # would be discarded.
  unless _derive_from_commits?(manual_sections)
    FastlaneCore::UI.message(
      "[Unreleased] holds #{_entry_total(manual_sections)} authored entries; " \
      "not deriving any from commit subjects"
    )
    filtered_commits = []
  end

  # === AI ENHANCEMENT ATTEMPT ===
  #
  # Three cases, three messages. Folding "nothing to derive" in with "no API
  # key" printed "ANTHROPIC_API_KEY not set" on a machine where the key was set
  # -- and the release log is the only post-mortem when a changelog comes out
  # wrong, so a line that misreports why is worse than no line.
  ai_result = nil
  if filtered_commits.empty?
    FastlaneCore::UI.message("Nothing to derive from commits; the section stands as authored")
  elsif !AIHelper.available?
    FastlaneCore::UI.message("ANTHROPIC_API_KEY not set, using template-based generation")
  else
    FastlaneCore::UI.message("Attempting AI-enhanced changelog generation...")
    ai_result = AIHelper.enhance_changelog(commits: filtered_commits, new_version: new_version)

    if ai_result
      FastlaneCore::UI.message("AI enhancement succeeded")
    else
      FastlaneCore::UI.important("AI enhancement returned no results, using template fallback")
    end
  end

  if ai_result
    added = ai_result[:added]
    changed = ai_result[:changed]
    fixed = ai_result[:fixed]
    removed = ai_result[:removed]
  else
    added = []
    changed = []
    fixed = []
    removed = []

    filtered_commits.each do |msg|
      case msg
      when /^feat(\(.+\))?:\s*(.+)/i
        added << $2.strip.capitalize
      when /^fix(\(.+\))?:\s*(.+)/i
        fixed << $2.strip.capitalize
      when /^(refactor|perf|style)(\(.+\))?:\s*(.+)/i
        changed << $3.strip.capitalize
      when /^(remove|revert)(\(.+\))?:\s*(.+)/i
        removed << $3.strip.capitalize
      when /^Add\s+(.+)/i
        added << $1.strip.capitalize
      when /^Fix\s+(.+)/i
        fixed << $1.strip.capitalize
      when /^(Update|Improve|Enhance|Refactor)\s+(.+)/i
        changed << $2.strip.capitalize
      when /^(Remove|Delete|Revert)\s+(.+)/i
        removed << $1.strip.capitalize
      end
    end
  end

  # Merge manual [Unreleased] notes into the appropriate buckets. Manual
  # entries come first so they read as the lead items in the changelog
  # section. "Improved" is a Keep-a-Changelog dialect that the existing
  # release-notes generator already understands — fold it into Changed.
  added   = (manual_sections['Added']   || []) + added
  changed = (manual_sections['Changed'] || []) + (manual_sections['Improved'] || []) + changed
  fixed   = (manual_sections['Fixed']   || []) + fixed
  removed = (manual_sections['Removed'] || []) + removed

  # Anything else the user wrote (Security, Deprecated, custom headers)
  # gets passed through to the new section verbatim, in original order.
  standard_headers = %w[Added Changed Fixed Removed Improved]
  extra_sections = manual_sections.reject { |header, _| standard_headers.include?(header) }

  added.uniq!
  changed.uniq!
  fixed.uniq!
  removed.uniq!

  # Bail out only if neither commits NOR manual notes produced anything.
  if added.empty? && changed.empty? && fixed.empty? && removed.empty? && extra_sections.empty?
    FastlaneCore::UI.important("No changelog entries derived from commits or [Unreleased] notes.")
    FastlaneCore::UI.important("Release notes will be left blank — add them manually in App Store Connect.")

    release_notes_path = File.join(Dir.pwd, 'metadata', 'en-US', 'release_notes.txt')
    File.write(release_notes_path, '') if File.exist?(release_notes_path)

    return false
  end

  date = Time.now.strftime("%Y-%m-%d")
  section = "## [#{new_version}] - #{date}\n"
  section += format_changelog_section("Added", added)
  section += format_changelog_section("Changed", changed)
  section += format_changelog_section("Fixed", fixed)
  section += format_changelog_section("Removed", removed)
  extra_sections.each do |header, items|
    section += format_changelog_section(header, items.uniq)
  end

  # Replace the [Unreleased] body with the empty Added/Changed/Fixed
  # skeleton followed by the new version section. Manual content has
  # already been merged into `section` above, so this reset is safe.
  unreleased_pattern = /## \[Unreleased\][^\n]*\n.*?(?=\n## \[|\n\[Unreleased\]:|\z)/m
  empty_skeleton = "## [Unreleased]\n\n### Added\n\n### Changed\n\n### Fixed\n"

  if content.match?(unreleased_pattern)
    new_content = content.sub(unreleased_pattern, "#{empty_skeleton}\n#{section}")
  else
    # No [Unreleased] block — insert one above the first version header.
    header_end = content.index("\n## [") || content.length
    new_content = content[0...header_end] + "\n\n#{empty_skeleton}\n#{section}" + content[header_end..-1].to_s
  end

  # Update footer links using the centralized REPO_URL from Constants.rb.
  # Patterns are anchored to start-of-line and use possessive [^\n]*+ to prevent
  # ReDoS on inputs with many repetitions of "[Unreleased]: ".
  new_content.gsub!(
    /^\[Unreleased\]: [^\n]*+/,
    "[Unreleased]: #{REPO_URL}/compare/v#{new_version}...HEAD"
  )

  version_link = "[#{new_version}]: #{REPO_URL}/compare/"
  unless new_content.include?(version_link)
    prev_version_match = new_content.match(/\[(\d+\.\d+\.\d+)\]: /)
    if prev_version_match
      prev_version = prev_version_match[1]
      new_link = "[#{new_version}]: #{REPO_URL}/compare/v#{prev_version}...v#{new_version}\n"
      new_content.sub!(/(^\[Unreleased\]: [^\n]*+\n)/, "\\1#{new_link}")
    else
      new_link = "[#{new_version}]: #{REPO_URL}/releases/tag/v#{new_version}\n"
      new_content.sub!(/(^\[Unreleased\]: [^\n]*+\n)/, "\\1#{new_link}")
    end
  end

  File.write(changelog_path, new_content)
  FastlaneCore::UI.message("CHANGELOG.md updated: #{new_version}")

  section
end

# Pre-flight: abort the lane immediately if v#{version} already exists as a
# tag locally or on origin. Local tags can leak in from a previous failed
# run; remote tags survive a `git tag -d` because git fetch will recreate
# them. Either way, the late `git tag -a` would crash and strand a release
# commit on local main.
def ensure_tag_available!(version:)
  tag = "v#{version}"

  if system("git rev-parse --verify --quiet refs/tags/#{tag} > /dev/null")
    FastlaneCore::UI.user_error!(
      "Tag #{tag} already exists locally. " \
      "Delete it (`git tag -d #{tag}`) and any orphan release commit on main " \
      "before retrying. If the remote also has the tag, also run " \
      "`git push origin :refs/tags/#{tag}` so it doesn't refetch."
    )
  end

  remote_ref = `git ls-remote origin refs/tags/#{tag} 2>/dev/null`.strip
  unless remote_ref.empty?
    FastlaneCore::UI.user_error!(
      "Tag #{tag} already exists on origin. " \
      "Delete it with `git push origin :refs/tags/#{tag}` before retrying " \
      "(or pick a different version)."
    )
  end
end

# Pre-flight: query App Store Connect to ensure the new version isn't
# already in use. App Store Connect rejects duplicate versionString values
# (even if the earlier upload was incomplete), and that rejection comes
# from `deliver` at the very end of the lane — after ~2 min of screenshots
# + archive, with the release commit and tag already pushed. Catching it
# here avoids the same expensive failure mode.
#
# Requires `app_store_connect_api_key` to have been called first so
# Spaceship is authenticated.
def ensure_version_available_on_app_store!(version:)
  require "spaceship"

  app = Spaceship::ConnectAPI::App.find(APP_IDENTIFIER)
  FastlaneCore::UI.user_error!("Could not find app '#{APP_IDENTIFIER}' on App Store Connect.") unless app

  existing = app.get_app_store_versions(filter: { versionString: version })
  return if existing.empty?

  # App Store Connect API migrated the version-status attribute from
  # appStoreState to appVersionState in 2024. Spaceship 2.233 still maps both,
  # but newer versions only populate app_version_state. Prefer the new name,
  # fall back to the legacy one, then to "unknown state" — without this
  # fallback chain a renamed-and-emptied field would silently mask the
  # actual ASC state behind a useless error message.
  record = existing.first
  state = record.app_version_state || record.app_store_state || "unknown state"
  FastlaneCore::UI.user_error!(
    "Version #{version} already exists on App Store Connect (state: #{state}). " \
    "App Store Connect rejects duplicate versionString values even when the " \
    "earlier upload was incomplete. Bump the marketing version higher than " \
    "#{version} before retrying, or remove the existing record on App Store " \
    "Connect."
  )
end

# What the release commit carries, relative to fastlane/ (where lanes run).
# The notes for every shipped locale, not just en-US: generate_release_notes
# writes them all and deliver uploads them all, so leaving any out records the
# wrong text for that listing and fails the next deploy's clean-tree check.
def release_commit_paths(locales: shipped_store_locales)
  ['../CHANGELOG.md'] +
    locales.map { |locale| "metadata/#{locale}/release_notes.txt" } +
    ['../LeavesOfBlocks.xcodeproj/project.pbxproj']
end

# Stage changelog/metadata/project edits and create the local release commit.
# Does NOT tag or push — see finalize_release for that. Splitting these lets
# the deploy lane gate the public-facing actions (tag + push) on a successful
# binary upload, so a failed `deliver` doesn't leave an orphan tag on origin.
def commit_release_local(version:)
  require 'shellwords'

  release_commit_paths.each { |path| sh("git add #{path.shellescape}") }

  # Bail out if there's nothing staged. Without this guard `git commit` would
  # exit non-zero, but `sh` would still raise — and the caller might mistake a
  # "nothing to commit" run for a partial success and run finalize_release.
  #
  # Note the project file is legitimately unchanged when a release ships the
  # version the project already states; the CHANGELOG and release notes are
  # what make this non-empty in that case.
  staged = sh("git diff --cached --name-only", log: false).strip
  if staged.empty?
    FastlaneCore::UI.user_error!(
      "No staged changes to commit for release v#{version}. " \
      "Did the version bump / changelog generation actually mutate disk? " \
      "Run `git status` to investigate."
    )
  end

  sh("git commit -m 'chore: Release v#{version}'")
  FastlaneCore::UI.success("Created local release commit for v#{version} (not yet pushed)")
end

# Is an executable of this name on PATH?
#
# A Ruby scan rather than `system("command -v ...")`: the gh invocation below
# deliberately avoids a shell, and this check should not quietly reintroduce
# one for the sake of a builtin.
def executable_in_path?(name)
  ENV.fetch('PATH', '').split(File::PATH_SEPARATOR).any? do |dir|
    next false if dir.empty?

    candidate = File.join(dir, name)
    File.file?(candidate) && File.executable?(candidate)
  end
end

# TestFlight's "What to Test" field. Apple caps it; truncate rather than let
# an upload be rejected for a field testers only skim.
TESTFLIGHT_NOTES_LIMIT = 4000

# Commit types worth showing a tester. A beta full of "chore: bump dependency"
# tells them nothing about what to exercise, and burying two real fixes among
# ten tooling commits is worse than showing neither.
TESTER_RELEVANT_TYPES = %w[feat fix perf refactor style revert].freeze

# Run a git command without a shell, returning empty on failure.
#
# stderr is captured and discarded rather than inherited. `git describe` on a
# repository with no tags writes "fatal: No names found, cannot describe
# anything" -- accurate, benign, and alarming to read in the middle of a
# release log for a case this code handles deliberately.
def _git_output(*args)
  require 'open3'
  out, _err, status = Open3.capture3('git', *args)
  status.success? ? out : ''
rescue StandardError
  ''
end

# Format a { heading => [items] } hash as plain text for TestFlight.
def format_testflight_notes(sections)
  return nil if sections.nil? || sections.empty?

  body = sections.map do |heading, items|
    next nil if items.nil? || items.empty?
    ([heading] + items.map { |item| "• #{item}" }).join("\n")
  end.compact

  body.empty? ? nil : body.join("\n\n")
end

# Format commit subjects as plain text, keeping only what a tester can act on.
# Conventional prefixes and the trailing PR number are stripped: "feat(grid):
# Add a hint button (#12)" reads as "Add a hint button".
def format_commit_notes(subjects)
  items = (subjects || []).map do |subject|
    match = subject.to_s.strip.match(/\A(\w+)(?:\([^)]*\))?!?:\s*(.+)\z/)
    next nil unless match && TESTER_RELEVANT_TYPES.include?(match[1].downcase)

    text = match[2].sub(/\s*\(#\d+\)\z/, '').strip
    text.empty? ? nil : "• #{text}"
  end.compact

  items.empty? ? nil : items.join("\n")
end

# Trim to TestFlight's limit, marking that something was cut so a tester does
# not read a sentence that stops mid-word and assume that is all there was.
def truncate_testflight_notes(text, limit: TESTFLIGHT_NOTES_LIMIT)
  return text if text.nil? || text.length <= limit

  marker = "\n\n… (truncated)"
  return text[0, limit] if limit <= marker.length

  text[0, limit - marker.length].rstrip + marker
end

# Build the "What to Test" text for a TestFlight upload.
#
# In order of preference: an explicit `notes:` lane argument, the CHANGELOG's
# [Unreleased] section, then tester-relevant commits since the last tag. The
# CHANGELOG comes first because it is written for humans and the release flow
# already depends on it being current; commits are the fallback that is always
# available.
#
# Never raises. Notes are a nicety and the upload is not: returning nil leaves
# the build without them, exactly as before this existed.
def testflight_notes(override: nil)
  candidate = override.to_s.strip
  return truncate_testflight_notes(candidate) unless candidate.empty?

  changelog_path = File.join(Dir.pwd, '..', 'CHANGELOG.md')
  if File.exist?(changelog_path)
    from_changelog = format_testflight_notes(_parse_unreleased_subsections(File.read(changelog_path)))
    return truncate_testflight_notes(from_changelog) if from_changelog
  end

  from_commits = format_commit_notes(commit_subjects_since_last_tag)
  return truncate_testflight_notes(from_commits) if from_commits

  FastlaneCore::UI.important("No [Unreleased] entries or tester-relevant commits — uploading without notes.")
  nil
rescue StandardError => e
  FastlaneCore::UI.important("Could not build TestFlight notes (#{e.message}); uploading without them.")
  nil
end

# Subjects of non-merge commits since the most recent tag, or every commit when
# the repository has no tags yet.
#
# The no-tag case omits the range rather than substituting a sentinel revision.
# An earlier version passed the empty-tree hash so that "#{ref}..HEAD" always
# had a left side; git happens to tolerate a tree there and returns the full
# history, but that is incidental rather than documented -- `A..B` means
# `B ^A`, and A is meant to be a commit. It also disagreed with
# update_changelog_from_commits, which drops the range in the same situation.
# Two functions reading the same history should not differ on how they ask.
def commit_subjects_since_last_tag
  tag = _git_output('describe', '--tags', '--abbrev=0').strip

  args = ['log', '--no-merges', '--format=%s']
  args.insert(1, "#{tag}..HEAD") unless tag.empty?

  _git_output(*args).split("\n").map(&:strip).reject(&:empty?)
end

# Compare what App Store Connect ended up with against what was sent.
#
# fastlane 2.238.0 uploaded every screenshot twice (#97): App Store Connect
# publishes a screenshot's checksum asynchronously after its state reaches
# COMPLETE, fastlane read the nil checksum as "not uploaded" and sent them
# again. Version 2.0.7 went to review showing 8 screenshots where there are 4,
# and nothing in this pipeline noticed -- the upload reported success.
#
# Warns rather than raises. It runs after deliver, so the binary and metadata
# are already up; a mismatch is something to go and fix in App Store Connect,
# not a reason to report the release as failed.
# The wrong register looks like this, per language.
#
# conventions/translation.md declares what each language's register *is*; this
# says what a violation of it looks like, which is not the same knowledge and
# does not belong in a document written for translators. Only languages whose
# register is a pronoun appear -- Japanese declares です/ます and Korean 해요체,
# neither of which is a word to grep for, so neither is guessed at.
FORMAL_REGISTER_MARKERS = {
  'de' => /\b(?:Sie|Ihre|Ihren|Ihrem|Ihrer|Ihnen)\b/,
  'fr' => /\b(?:vous|votre|vos)\b/i,
  'es' => /\bustedes?\b/i,
  'nl' => /\buw\b/i
}.freeze

# Store locale and app language together, from the manifest that pairs them.
#
# Read rather than derived: fastlane/metadata is keyed by store locale and the
# register table by app language, and truncating "de-DE" to "de" is exactly the
# guess .locales' two columns exist to prevent.
def shipped_locale_pairs(root: project_root('.locales'))
  require 'shellwords'

  unless root
    FastlaneCore::UI.user_error!("Could not locate .locales starting from #{Dir.pwd}")
  end

  script = File.join(root, 'scripts', 'check-locales.sh')
  output = `#{script.shellescape} --pairs 2>&1`

  unless $?.success?
    FastlaneCore::UI.user_error!("Could not read the shipped locale pairs:\n#{output.strip}")
  end

  output.split("\n").map(&:split).reject(&:empty?)
end

# The register each language declares, parsed from the table in
# conventions/translation.md. Returns {app_language => register text}.
def declared_registers(root:)
  path = File.join(root, 'conventions', 'translation.md')
  return {} unless File.exist?(path)

  File.read(path).lines.each_with_object({}) do |line, registers|
    # | German (`de`) | `du` | what German games use |
    match = line.match(/^\|[^|]*`([a-zA-Z-]+)`[^|]*\|([^|]*)\|/)
    next unless match

    registers[match[1]] = match[2].strip
  end
end

# Check the generated release notes before deliver uploads them.
#
# Both defects that reached ten App Store listings in 2.1.0 were found by a
# person reading the files afterwards, with every check in the repository
# green: the English template written to all ten locales, and a scoring claim
# the app contradicts. Nothing between the generator and deliver read the text.
#
# This raises rather than warns, unlike verify_uploaded_screenshots. That one
# runs after the upload and can only tell you to go look; this one runs before
# anything has been sent, where stopping costs a re-run and not a listing.
#
# What it does not check is whether the prose is any good, or true. A claim
# like "10 points per square" can only be checked against the app, and a
# listing that reads badly still reads badly in grammatical sentences. This
# catches the mechanical failures, which is what every defect so far has been.
def verify_release_notes(root: project_root('CHANGELOG.md'), locales: nil, pairs: nil)
  unless root
    FastlaneCore::UI.user_error!("Could not locate the project root starting from #{Dir.pwd}")
  end

  # Every store locale is checked, not only the paired ones.
  # generate_release_notes writes a file for each locale in this same list, and
  # a row shipping store-side only -- a localized listing for an English build,
  # which .locales allows and explains -- would otherwise be written and never
  # looked at. The pairs answer a narrower question: which language a listing
  # is written in, which only the register check needs and only paired rows
  # have an answer for.
  locales ||= shipped_store_locales(root: root)
  pairs ||= shipped_locale_pairs(root: root)
  language_of = pairs.to_h
  registers = declared_registers(root: root)
  problems = []
  by_locale = {}

  locales.each do |store_locale|
    app_language = language_of[store_locale]
    path = File.join(root, 'fastlane', 'metadata', store_locale, 'release_notes.txt')

    unless File.exist?(path)
      problems << "#{store_locale}: no release_notes.txt, but .locales declares the listing"
      next
    end

    text = File.read(path)
    if text.strip.empty?
      problems << "#{store_locale}: release_notes.txt is empty"
      next
    end

    by_locale[store_locale] = text

    # The App Store limit is 4000. Being at it means something upstream failed
    # to truncate, so it is reported rather than trimmed here.
    if text.length > 4000
      problems << "#{store_locale}: #{text.length} characters, over the App Store limit of 4000"
    end

    # "Never translate: Game Center, Leaves of Blocks, ..." -- the convention
    # already says so. A listing that never names the product has renamed it.
    unless text.include?('Leaves of Blocks')
      problems << "#{store_locale}: never names Leaves of Blocks; the product name was translated"
    end

    # Store copy describing a line break by printing one is a developer
    # reading their own bug report back to a player.
    if text.match?(/\\[nt]/)
      problems << "#{store_locale}: contains a literal escape sequence"
    end

    marker = app_language && FORMAL_REGISTER_MARKERS[app_language]
    declared = app_language && registers[app_language]
    # Skipped when the convention itself declares the formal form: the file is
    # the authority on which register is wanted, and this only knows what the
    # other one looks like.
    if marker && declared && !declared.match?(marker) && text.match?(marker)
      problems << "#{store_locale}: formal register, but conventions/translation.md " \
                  "declares #{declared.split(',').first.strip} for #{app_language}"
    end

    # A store-only listing carries the English build's copy, so the closing
    # rule applies to it by its locale rather than by a language it has none of.
    english = (app_language || store_locale).start_with?('en')
    next unless english

    closings = text.lines.count { |line| line.match?(/thank(?:s|\syou)?\b/i) }
    if closings > 1
      problems << "#{store_locale}: closes #{closings} times"
    end
  end

  # Ten locales cannot legitimately hold the same bytes. When they do, the
  # generator fell back to its English template and wrote it everywhere --
  # which is precisely what 2.1.0 uploaded.
  by_locale.group_by { |_, text| text }.each_value do |group|
    next if group.length < 2

    locales = group.map(&:first).sort.join(', ')
    problems << "#{locales}: identical notes, which is the English template written to every listing"
  end

  if problems.any?
    FastlaneCore::UI.user_error!(
      "Release notes are not fit to upload:\n" +
      problems.map { |p| "  #{p}" }.join("\n") +
      "\n\nFix the notes (or the generator) and run the lane again; nothing has been uploaded."
    )
  end

  FastlaneCore::UI.message("Release notes verified for #{locales.join(', ')}")
  true
end

# Lists what is wrong with the screenshot set deliver is about to upload: a
# language or device with fewer screens than the rest, or images from a device
# that is not a screenshot device. Empty when the set is complete.
#
# snapshot reports a failed language and carries on, and deliver overwrites
# each listing's screenshots with whatever is on disk, so a flaky capture used
# to reach the App Store as a listing with screenshots missing (#235).
#
# The expected screens are the union of what was captured across every set,
# not a list kept here: the UI test is the one place that decides which screens
# exist, and a set is short exactly when another set has a screen it lacks.
def incomplete_screenshot_sets(dir:, locales:, devices:)
  # Longest first, so a device whose name prefixes another's ("iPhone 18 Pro"
  # and "iPhone 18 Pro Max") is matched to the right one.
  by_length = devices.sort_by { |device| -device.length }
  screens = Hash.new { |hash, key| hash[key] = [] }
  strays = Hash.new { |hash, key| hash[key] = Hash.new(0) }

  locales.each do |locale|
    Dir.glob(File.join(dir, locale, '*.png')).each do |path|
      name = File.basename(path, '.png')
      device = by_length.find { |candidate| name.start_with?("#{candidate}-") }
      if device
        screens[[locale, device]] << name.delete_prefix("#{device}-")
      else
        strays[locale][name.sub(/-\d+_[^-]*\z/, '')] += 1
      end
    end
  end

  expected = screens.values.flatten.uniq.sort
  return ['no screenshots found'] if expected.empty?

  problems = []
  locales.each do |locale|
    devices.each do |device|
      missing = expected - screens[[locale, device]]
      problems << "#{locale} / #{device}: missing #{missing.join(', ')}" if missing.any?
    end
    strays[locale].each do |device, count|
      problems << "#{locale}: #{count} screenshots from #{device}, which is not a screenshot device"
    end
  end

  # deliver uploads every folder it finds, so one for a language that is no
  # longer shipped would be uploaded too. A fresh capture clears the directory
  # first; screenshots_only uploads whatever is there.
  (Dir.children(dir).select { |entry| File.directory?(File.join(dir, entry)) } - locales).sort.each do |extra|
    problems << "#{extra}: screenshots for a language that is not shipped"
  end
  problems
end

# Stops the lane when the screenshot set is incomplete, before anything is
# committed or uploaded. Recapturing is cheap; a listing without screenshots,
# or a build number spent on one, is not.
def ensure_screenshots_complete!(dir:, locales:, devices:)
  problems = incomplete_screenshot_sets(dir: dir, locales: locales, devices: devices)
  if problems.any?
    FastlaneCore::UI.user_error!(
      "Screenshots are incomplete, so nothing has been uploaded:\n" +
      problems.map { |p| "  #{p}" }.join("\n") +
      "\n\nRecapture them with `fastlane ios screenshots` and run the lane again."
    )
  end

  FastlaneCore::UI.message("Screenshots complete for #{locales.length} languages on #{devices.join(', ')}")
  true
end

# The gate as the lanes use it, checked against the languages and devices
# snapshot captures, in the directory deliver uploads from. deliver and snapshot
# resolve SCREENSHOTS_PATH from the repository root, but lane code like this
# runs with Dir.pwd at fastlane/, so it is resolved against the project root
# rather than the working directory (#238).
def ensure_app_store_screenshots_complete!(root: project_root('.xcode-version'))
  FastlaneCore::UI.user_error!("Could not locate the project root from #{Dir.pwd}") unless root

  ensure_screenshots_complete!(
    dir: File.expand_path(SCREENSHOTS_PATH, root),
    locales: SCREENSHOT_LANGUAGES,
    devices: SCREENSHOT_DEVICES
  )
end

def verify_uploaded_screenshots
  # Resolved through project_root, not Dir.pwd. fastlane runs with Dir.pwd at
  # either the repo root or fastlane/, so a hardcoded relative glob finds
  # nothing from the root -- and this method returns early on an empty result,
  # so it would have reported nothing and looked like it had checked. A
  # verifier that silently no-ops is worse than no verifier: the run stays
  # green either way, and only one of those means the listing is correct.
  root = project_root(File.join('fastlane', 'screenshots'))
  unless root
    FastlaneCore::UI.important("Could not locate fastlane/screenshots; skipping screenshot verification.")
    return
  end

  local_by_locale = Hash.new(0)
  Dir.glob(File.join(root, 'fastlane', 'screenshots', '*', '*.png')).each do |path|
    next if path.include?('/framed/')
    local_by_locale[File.basename(File.dirname(path))] += 1
  end

  if local_by_locale.empty?
    FastlaneCore::UI.important("No local screenshots found; nothing to verify against.")
    return
  end

  app = Spaceship::ConnectAPI::App.find(APP_IDENTIFIER)
  version = app.get_edit_app_store_version
  return unless version

  mismatches = []
  version.get_app_store_version_localizations.each do |loc|
    remote = loc.get_app_screenshot_sets.sum { |set| (set.app_screenshots || []).count }
    expected = local_by_locale[loc.locale]
    next if expected.zero?

    if remote == expected
      FastlaneCore::UI.message("Screenshots for #{loc.locale}: #{remote}, as sent")
    else
      mismatches << "#{loc.locale}: App Store Connect has #{remote}, #{expected} were sent"
    end
  end

  return if mismatches.empty?

  FastlaneCore::UI.important("Screenshot count mismatch — check the listing before the version is reviewed:")
  mismatches.each { |m| FastlaneCore::UI.important("  #{m}") }
  FastlaneCore::UI.important("`fastlane ios screenshots_only` replaces the set.")
rescue StandardError => e
  FastlaneCore::UI.important("Could not verify screenshot counts (#{e.message}); check the listing by hand.")
end

# App Store version states in which the edit version can still take a release.
#
# App Store Connect keeps returning a version from get_edit_app_store_version
# right through review, so "there is an edit version" says nothing about
# whether anything can be written into it. These are the states where it
# genuinely can be: waiting on the developer, or handed back to them.
APP_STORE_EDITABLE_STATES = %w[
  PREPARE_FOR_SUBMISSION
  DEVELOPER_REJECTED
  REJECTED
  METADATA_REJECTED
  INVALID_BINARY
].freeze

# Whether the App Store version slot can accept a release: :none, :editable or
# :locked.
#
# Default-deny, because the two mistakes cost very different amounts. Reading
# an unfamiliar state as locked costs a maintainer one glance at the state name
# printed beside it. Reading it as editable costs a release that dies at
# upload_to_app_store -- after update_changelog_from_commits has committed, the
# marketing version has been bumped, and a build number has been spent. Apple
# has added states to this enumeration before.
def _app_store_slot_status(state)
  return :none if state.nil? || state.to_s.strip.empty?

  APP_STORE_EDITABLE_STATES.include?(state.to_s) ? :editable : :locked
end

# The preflight verdict on the release slot: [:ok | :fail, message].
#
# Pure, so the mapping is tested without App Store Connect. The locked message
# names both remedies deliberately: waiting keeps the queued version's place in
# review, removing it forfeits that, and a row that says only "blocked" leaves
# the reader to discover the difference at the worst moment.
def _release_slot_row(version:, state:)
  case _app_store_slot_status(state)
  when :none
    [:ok, 'free — no version in progress']
  when :editable
    [:ok, "#{version} (#{state}) can take a release"]
  else
    [:fail, "#{version} is #{state}; the slot frees when it is approved and " \
            "released, or when it is removed from review"]
  end
end

# How the pending-submission row reads. Pure for the same reason.
#
# "#{version} (#{build}) ready to submit" was printed unconditionally, so a
# version already sitting in review advertised itself as one waiting to be
# sent -- and the obvious next move on reading that is to run `submit` against
# a version Apple is already holding (#148).
def _describe_pending_submission(version:, state:, build:)
  return nil if version.nil? || version.to_s.strip.empty?

  unless _app_store_slot_status(state) == :editable
    return "#{version} is #{state}, not awaiting submission"
  end

  build ? "#{version} (#{build}) ready to submit" : "#{version} has no processed build yet"
end

# The version App Store Connect is holding, and the state it is in.
#
# Deliberately not read from the project file. After a release the project has
# already moved to the next development version (#95), so on the day 2.0.7 is
# awaiting review the project says 2.0.8 -- and submitting against that finds
# no build at all. App Store Connect is the only thing that knows which version
# is actually pending.
#
# Returns { version:, state:, status: }, or nil when there is no edit version.
#
# A failed read raises rather than returning nil, and the distinction is the
# whole point: nil means "the slot is empty", which is a PASS. Rescuing to nil
# would make an unreachable App Store Connect indistinguishable from a free
# slot, so a network blip would report "Release slot: free" and wave through the
# release this check exists to stop -- the same false green in a new place.
#
# Both callers are better off with the exception. _preflight rescues per row and
# records the message, so the row reads as failed for the reason it failed; the
# submit lane aborts saying App Store Connect could not be read, rather than
# claiming nothing is awaiting submission.
def app_store_edit_version
  app = Spaceship::ConnectAPI::App.find(APP_IDENTIFIER)

  # Three accessors, because one is not enough to see the slot.
  # get_edit_app_store_version filters on a fixed state list that stops at
  # WAITING_FOR_REVIEW, so the moment Apple starts reviewing it returns nil --
  # and nil means "free", which passes. Watched happen: 2.0.7 moved
  # WAITING_FOR_REVIEW -> IN_REVIEW and this row flipped from correctly failing
  # to "free — no version in progress" while Apple was reviewing it.
  #
  # A version in review or awaiting release holds the slot just as firmly as one
  # being prepared. Spaceship's own filters define which states each accessor
  # covers, so they are asked rather than re-listed here.
  edit = app.get_edit_app_store_version ||
         app.get_in_review_app_store_version ||
         app.get_pending_release_app_store_version
  return nil unless edit

  {
    version: edit.version_string,
    state: edit.app_store_state,
    status: _app_store_slot_status(edit.app_store_state)
  }
rescue StandardError => e
  raise "Could not read the pending version from App Store Connect: #{e.message}"
end

# Build number of the most recent processed build for a marketing version.
#
# Submitting requires a build attached to the version, and App Store Connect
# will not attach one that is still processing -- which is why submitting by
# hand meant picking from a dropdown. A binary spends minutes in processing
# after upload, so this waits rather than assuming.
#
# Returns nil rather than raising when nothing becomes available; the caller
# decides whether that is fatal.
def latest_processed_build_number(version:, timeout: 1800, poll: 30)
  deadline = Time.now + timeout
  reported_waiting = false

  loop do
    app = Spaceship::ConnectAPI::App.find(APP_IDENTIFIER)
    builds = Spaceship::ConnectAPI::Build.all(
      app_id: app.id,
      version: version,
      processing_states: Spaceship::ConnectAPI::Build::ProcessingState::VALID,
      sort: "-uploadedDate",
      limit: 1
    )

    build = builds.first
    return build.version if build

    if Time.now >= deadline
      # Silent when timeout is 0. preflight uses that for a non-blocking peek,
      # and "no processed build after 0s" is the normal answer there -- logging
      # it would put a warning line through the middle of the preflight table
      # for a row that is already reporting the same thing.
      FastlaneCore::UI.important("No processed build for #{version} after #{timeout}s.") if timeout.positive?
      return nil
    end

    unless reported_waiting
      FastlaneCore::UI.message("Waiting for a build of #{version} to finish processing...")
      reported_waiting = true
    end
    sleep(poll)
  end
rescue StandardError => e
  FastlaneCore::UI.important("Could not determine a processed build for #{version}: #{e.message}")
  nil
end

# Publish a GitHub Release for a tag that has already been pushed.
#
# Named for exactly what shipped: the tag is v<version>, the notes are that
# version's CHANGELOG section, and the build number that went to App Store
# Connect is recorded in the body. One version string identifies the App Store
# submission, the git tag and the GitHub Release.
#
# Soft-fails by design. This runs after deliver has succeeded and the tag is
# already public, so the release is done whatever happens here. A missing `gh`
# or a transient API error should leave a warning and a one-line manual fix,
# not fail a lane whose binary is already on App Store Connect.
def publish_github_release(version:, build_number: nil)
  tag = "v#{version}"

  unless executable_in_path?('gh')
    FastlaneCore::UI.important("gh not found — skipping GitHub Release for #{tag}.")
    FastlaneCore::UI.important("Create it later with: gh release create #{tag} --title #{tag} --notes-file <file>")
    return false
  end

  changelog_path = File.join(Dir.pwd, '..', 'CHANGELOG.md')
  notes = File.exist?(changelog_path) ? extract_changelog_section(File.read(changelog_path), version) : nil

  if notes.nil?
    FastlaneCore::UI.important("No CHANGELOG section for #{version} — skipping GitHub Release.")
    return false
  end

  notes += "\n\nApp Store build: #{version} (#{build_number})" if build_number

  require 'tempfile'
  file = Tempfile.new(['release-notes', '.md'])
  begin
    file.write(notes)
    file.close

    # Array form: no shell, so nothing in the notes path or tag is interpreted.
    if system('gh', 'release', 'create', tag, '--title', tag, '--notes-file', file.path)
      FastlaneCore::UI.success("Published GitHub Release #{tag}")
      true
    else
      FastlaneCore::UI.important("Could not publish GitHub Release #{tag} — the release itself is unaffected.")
      FastlaneCore::UI.important("Retry with: gh release create #{tag} --title #{tag} --notes-file <file>")
      false
    end
  ensure
    file.unlink
  end
end

# Tag the commit at HEAD and push commit + tag to origin/main. Run ONLY after
# the binary upload (deliver) has succeeded — otherwise a failed upload
# strands a public tag pointing at a release that never shipped.
def finalize_release(version:, build_number: nil)
  # Defensive: tag must attach to the release commit we just made.
  head_subject = sh("git log -1 --pretty=%s", log: false).strip
  expected = "chore: Release v#{version}"
  unless head_subject == expected
    FastlaneCore::UI.user_error!(
      "Refusing to tag: HEAD commit subject is '#{head_subject}', expected '#{expected}'. " \
      "The release commit appears to be missing or out of order — investigate before retrying."
    )
  end

  sh("git tag -a v#{version} -m 'Release version #{version}'")
  sh("git push origin main")
  sh("git push origin v#{version}")

  FastlaneCore::UI.success("Tagged and pushed v#{version}")

  # After the tag exists on origin, so `gh release create` attaches to it
  # rather than creating one. Soft-fails; see publish_github_release.
  publish_github_release(version: version, build_number: build_number)
end

# ─────────────────────────────────────────────────────────────────────────────
# Release preflight
#
# Every read-only check the release path depends on, run together and reported
# as one table. Nothing here writes to the repository, the project file, or App
# Store Connect.
#
# It exists because the release pipeline changed substantially without ever
# running: build numbers from App Store Connect, the Xcode floor, phased
# rollout, the GitHub Release step, TestFlight notes and the derived simulator
# runtime all had their first live exercise scheduled for a real release. This
# moves the discoverable half of that somewhere failure is free.
#
# What it deliberately cannot cover: signing, archiving, upload, submission,
# phased rollout, and the gh call itself. Those still first run for real. Run
# `beta` before `deploy` so signing and the archive are exercised against
# TestFlight rather than the App Store.
# ─────────────────────────────────────────────────────────────────────────────

# One row of the report. A failing check is recorded rather than raised, so a
# single problem does not hide the others -- learning that three things are
# wrong beats fixing them one run at a time.
def _preflight(rows, name, severity: :fail)
  value = yield
  if value.nil? || (value.respond_to?(:empty?) && value.empty?)
    rows << [name, severity, 'not available']
  else
    rows << [name, :ok, value.to_s]
  end
rescue StandardError => e
  rows << [name, severity, e.message.to_s.lines.first.to_s.strip]
end

# The subset of `devices` with no available simulator on the runtime whose
# point version is `runtime_version`. `runtimes` and `simulators` are the parsed
# output of `xcrun simctl list -j runtimes` and `... devices`.
#
# A runtime existing is not enough: installing iOS 27 creates iPhone 18 models
# and no 17 Pro, though it still supports that device type. preflight checked
# only the runtime, passed, and deploy then failed at screenshots (#180).
def missing_simulator_devices(devices:, runtime_version:, runtimes:, simulators:)
  runtime = runtimes.fetch('runtimes', []).find { |r| r['version'] == runtime_version && r['isAvailable'] }
  return devices.dup unless runtime

  available = simulators.fetch('devices', {}).fetch(runtime['identifier'], [])
                        .select { |d| d['isAvailable'] }
                        .map { |d| d['name'] }
  devices.reject { |name| available.include?(name) }
end

# The command that creates `name` on the runtime `runtime_version` resolves
# to, or nil when that runtime is not installed. The device type is given by
# name, which simctl accepts in place of its identifier.
def simulator_create_command(name:, runtime_version:, runtimes:)
  runtime = runtimes.fetch('runtimes', []).find { |r| r['version'] == runtime_version && r['isAvailable'] }
  return nil unless runtime

  # Single quotes rather than Shellwords' backslashes: the command is printed
  # in the preflight table to be read and pasted.
  quoted = "'#{name.gsub("'") { %q('\\'') }}'"
  "xcrun simctl create #{quoted} #{quoted} #{runtime['identifier']}"
end

def _simctl_json(kind)
  require 'json'
  require 'open3'
  out, status = Open3.capture2('xcrun', 'simctl', 'list', '-j', kind)
  raise "xcrun simctl list #{kind} failed" unless status.success?

  JSON.parse(out)
end

def run_release_preflight(api_key:, bump_type:)
  rows = []

  _preflight(rows, 'Xcode meets minimum') do
    require 'shellwords'
    ensure_minimum_xcode_version!

    # Resolved the same way ensure_minimum_xcode_version! does. A hardcoded
    # "../scripts" points outside the repository when fastlane runs from the
    # root, which would fail this row while Xcode was perfectly fine -- a
    # preflight that invents failures is worse than one that does not exist.
    root = project_root(File.join('scripts', 'xcode-version.sh'))
    raise 'could not locate scripts/xcode-version.sh' unless root

    script = File.join(root, 'scripts', 'xcode-version.sh')
    "#{`#{script.shellescape} --min`.strip} or newer"
  end

  _preflight(rows, 'Working tree clean') do
    _git_output('status', '--porcelain').strip.empty? ? 'clean' : (raise 'uncommitted changes present')
  end

  _preflight(rows, 'On main') do
    branch = _git_output('rev-parse', '--abbrev-ref', 'HEAD').strip
    branch == 'main' ? branch : (raise "on '#{branch}', release requires main")
  end

  runtime_version = nil
  _preflight(rows, 'Simulator runtime') do
    runtime_version = simulator_runtime_version
  end

  # deploy captures screenshots on these devices, on the runtime above.
  _preflight(rows, 'Screenshot devices') do
    raise 'simulator runtime unresolved' unless runtime_version

    runtimes = _simctl_json('runtimes')
    missing = missing_simulator_devices(
      devices: SCREENSHOT_DEVICES, runtime_version: runtime_version,
      runtimes: runtimes, simulators: _simctl_json('devices')
    )
    unless missing.empty?
      create = simulator_create_command(name: missing.first, runtime_version: runtime_version, runtimes: runtimes)
      raise "#{missing.join(', ')} not on iOS #{runtime_version}; update SCREENSHOT_DEVICES, or: #{create}"
    end

    "#{SCREENSHOT_DEVICES.join(', ')} on iOS #{runtime_version}"
  end

  _preflight(rows, 'App Store Connect auth') do
    latest = next_build_number(api_key: api_key)
    "reachable, next build #{latest}"
  end

  # Mirrors _release_core: with no bump_type a release ships the version the
  # project already states. Previewing a patch bump instead would show a target
  # the deploy would not actually use.
  target_version = nil
  _preflight(rows, 'Target version') do
    current = read_marketing_version(xcodeproj: XCODE_PROJECT, target_name: MAIN_SCHEME)
    target_version = _resolve_target_version(current: current, bump_type: bump_type)
    target_version == current ? "#{current} (as the project states)" : "#{current} -> #{target_version}"
  end

  _preflight(rows, 'Tag available') do
    raise 'target version unresolved' unless target_version
    ensure_tag_available!(version: target_version)
    "v#{target_version} is free"
  end

  _preflight(rows, 'Version free on ASC') do
    raise 'target version unresolved' unless target_version
    ensure_version_available_on_app_store!(version: target_version)
    "#{target_version} not yet used"
  end

  # The row whose absence let #95 through. The checks above validate the version
  # a future `deploy` would ship; a `beta` uploads under the version the project
  # states right now, and App Store Connect refuses builds under an approved
  # one. Passing preflight and then failing an upload it could have predicted is
  # worse than no preflight, because the green result is what convinced you to
  # run it.
  _preflight(rows, 'TestFlight accepts current version') do
    current = read_marketing_version(xcodeproj: XCODE_PROJECT, target_name: MAIN_SCHEME)
    ensure_version_available_on_app_store!(version: current)
    "#{current} can still take builds"
  rescue StandardError
    raise "#{read_marketing_version(xcodeproj: XCODE_PROJECT, target_name: MAIN_SCHEME)} is already released; " \
          "beta will be refused until the project moves to the next version"
  end

  # Submission-path rows. #98: submitting by hand surfaced three things the
  # pipeline never touched, so deploy_and_submit would have failed or produced
  # a bad submission with nothing to warn first.
  _preflight(rows, 'Age rating config') do
    root = project_root(File.join('fastlane', 'metadata', 'app_rating_config.json'))
    raise 'fastlane/metadata/app_rating_config.json is missing' unless root

    require 'json'
    config = JSON.parse(File.read(File.join(root, 'fastlane', 'metadata', 'app_rating_config.json')))
    required = %w[socialMedia socialMediaAgeRestricted messagingAndChat userGeneratedContent]
    missing = required.reject { |k| config.key?(k) }
    raise "missing answers: #{missing.join(', ')}" unless missing.empty?

    "#{config.keys.count} answers, social-media questions included"
  end

  # Read once and shared by the two rows below, rather than paying for the same
  # round trip twice. A failed read is captured and re-raised inside each row,
  # so _preflight records it as that row's failure rather than aborting the
  # whole table on the way to building it.
  pending = nil
  pending_error = nil
  begin
    pending = app_store_edit_version
  rescue StandardError => e
    pending_error = e
  end

  # The row whose absence let a green preflight sit in front of a release that
  # could not have worked (#149). Every other blocking condition here is a
  # :fail, and this one guarantees failure at upload_to_app_store -- after the
  # changelog is committed, the version bumped, and a build uploaded.
  _preflight(rows, 'Release slot') do
    raise pending_error if pending_error

    status, message = _release_slot_row(version: pending&.fetch(:version), state: pending&.fetch(:state))
    raise message if status == :fail

    message
  end

  _preflight(rows, 'Pending submission', severity: :warn) do
    raise pending_error if pending_error
    next nil unless pending

    # Only a version genuinely waiting on the developer needs its build looked
    # up; one in review is reported by state alone.
    build = pending[:status] == :editable ? latest_processed_build_number(version: pending[:version], timeout: 0) : nil
    _describe_pending_submission(version: pending[:version], state: pending[:state], build: build)
  end

  # Counts entries, not lines. A block of empty "### Added" / "### Changed" /
  # "### Fixed" headers is five lines, and this row reported exactly that --
  # "5 line(s) under [Unreleased]", green -- across 26 commits that had
  # authored nothing, right up to the release that would have written the App
  # Store notes from commit subjects instead (conventions/changelog.md).
  _preflight(rows, 'CHANGELOG section') do
    raise 'target version unresolved' unless target_version
    path = File.join(Dir.pwd, '..', 'CHANGELOG.md')
    raise 'CHANGELOG.md not found' unless File.exist?(path)

    count = _unreleased_entry_count(File.read(path))
    if count.zero?
      raise '[Unreleased] holds no entries; write what changed for players before releasing'
    end

    "#{count} authored #{count == 1 ? 'entry' : 'entries'} under [Unreleased]"
  end

  _preflight(rows, 'TestFlight notes') do
    notes = testflight_notes
    notes ? "#{notes.length} chars" : nil
  end

  # gh only warns: publish_github_release soft-fails by design, so its absence
  # must not read as a blocked release.
  _preflight(rows, 'gh for GitHub Release', severity: :warn) do
    executable_in_path?('gh') ? 'present' : nil
  end

  width = rows.map { |r| r[0].length }.max
  FastlaneCore::UI.message('')
  rows.each do |name, status, detail|
    icon = { ok: '✓', warn: '!', fail: '✗' }[status]
    line = format("  %s  %-#{width}s  %s", icon, name, detail)
    case status
    when :ok   then FastlaneCore::UI.success(line)
    when :warn then FastlaneCore::UI.important(line)
    else            FastlaneCore::UI.error(line)
    end
  end
  FastlaneCore::UI.message('')

  failures = rows.count { |r| r[1] == :fail }
  warnings = rows.count { |r| r[1] == :warn }

  if failures.positive?
    FastlaneCore::UI.user_error!("Preflight failed: #{failures} check(s) would block a release.")
  end

  FastlaneCore::UI.success("Preflight passed#{warnings.positive? ? " with #{warnings} warning(s)" : ''}.")
  FastlaneCore::UI.important('Not covered: signing, archive, upload, submission, phased rollout.')
  FastlaneCore::UI.important('Run `beta` before `deploy` to exercise those against TestFlight first.')
  rows
end

# Move the project onto the next development version after a release.
#
# Runs AFTER the tag is pushed, deliberately. The tag must point at a commit
# where MARKETING_VERSION states the version that shipped -- that is the
# traceability #63 established, and bumping before tagging would break it.
#
# Why bump at all: App Store Connect refuses further builds under an approved
# version. Left at the just-shipped number, the project makes `beta` unusable
# from approval until the next release. Moving to the next patch immediately
# means TestFlight builds during development go out as X.Y.Z+1 (n), which is
# also what the next `deploy` will ship.
#
# Soft-fails. The release is already public by this point; a push failure here
# is a chore to finish by hand, not a reason to report the release as failed.
def begin_next_development_version(shipped_version:)
  next_version = _resolve_bump(current: shipped_version, bump_type: 'patch')

  bump_marketing_version(
    xcodeproj: XCODE_PROJECT,
    target_name: MAIN_SCHEME,
    version: next_version
  )

  sh("git add ../LeavesOfBlocks.xcodeproj/project.pbxproj")
  sh("git commit -m 'chore: Begin development on v#{next_version}'")
  sh("git push origin main")

  FastlaneCore::UI.success("Project moved to v#{next_version} for development")
  next_version
rescue StandardError => e
  FastlaneCore::UI.important("Could not move the project to the next version: #{e.message}")
  FastlaneCore::UI.important("The release itself is unaffected. Finish by hand, or `beta` will be")
  FastlaneCore::UI.important("refused until it is done:")
  FastlaneCore::UI.important("  set MARKETING_VERSION to the next patch, commit, push")
  nil
end

# Canonical release flow shared by `deploy` and `deploy_and_submit`. The
# only behavioral difference between those two lanes is the value of
# `submit:` passed through to `deliver`.
#
# Order is structured so that:
#   - All cheap remote validations run before any disk mutation.
#   - Screenshot capture (UI tests, occasionally flaky) runs before disk
#     mutation, so a flaky run doesn't strand a CHANGELOG/version bump.
#   - Local commit happens before archive/upload, so if archive or deliver
#     fails we have one local commit to undo (`git reset --hard HEAD~1`)
#     instead of an orphan tag pushed to origin.
#   - Tag + push to origin happen ONLY after deliver returns success.
def _release_core(api_key:, options:, submit:)
  FastlaneCore::UI.message("▸ Pre-flight: git status + branch")
  ensure_git_status_clean
  ensure_git_branch(branch: 'main')

  # MARKETING_VERSION states the version under development, so a release ships
  # what the project already says. `version:` is only needed to change train --
  # minor, major, or an explicit number -- and is applied before shipping.
  #
  # It used to be required and always bumped at release time, which left the
  # project sitting at the just-shipped version between releases. App Store
  # Connect refuses further builds under an approved version, so `beta` was
  # unusable from the moment a release was approved until the next deploy --
  # exactly when a TestFlight build is most wanted. See #95.
  FastlaneCore::UI.message("▸ Resolving target version")
  new_version = _resolve_target_version(
    current: read_marketing_version(xcodeproj: XCODE_PROJECT, target_name: MAIN_SCHEME),
    bump_type: options[:version]
  )
  FastlaneCore::UI.message("Target version: #{new_version}")

  FastlaneCore::UI.message("▸ Verifying tag availability (local + origin)")
  ensure_tag_available!(version: new_version)

  FastlaneCore::UI.message("▸ Verifying version availability on App Store Connect")
  ensure_version_available_on_app_store!(version: new_version)

  # Screenshots before disk mutations — UI tests are flaky enough that we'd
  # rather find out before bumping CHANGELOG/version. snapshot reports a failed
  # language and carries on, so the set is checked here rather than trusted.
  FastlaneCore::UI.message("▸ Capturing screenshots")
  build_for_testing
  capture_screenshots(
    number_of_retries: SCREENSHOT_CAPTURE_RETRIES,
    only_testing: ["LeavesOfBlocksUITests/LeavesOfBlocksUITests/testCaptureScreenshots"]
  )
  FastlaneCore::UI.message("▸ Verifying captured screenshots")
  ensure_app_store_screenshots_complete!

  FastlaneCore::UI.message("▸ Updating changelog from commits")
  changelog_updated = update_changelog_from_commits(new_version: new_version)

  # new_version, resolved once above, is the single identity for this release:
  # the project's MARKETING_VERSION, the App Store submission, the git tag and
  # the GitHub Release all carry it. Passing it explicitly (rather than
  # re-deriving it from the bump type here) removes the second, independent
  # computation that could disagree with the first.
  FastlaneCore::UI.message("▸ Setting marketing version")
  bump_marketing_version(
    xcodeproj: XCODE_PROJECT,
    target_name: MAIN_SCHEME,
    version: new_version
  )

  if changelog_updated
    FastlaneCore::UI.message("▸ Generating release notes")
    generate_release_notes(version: new_version)

    # Before the commit, before the build number is spent, before anything is
    # uploaded: a failure here costs a re-run. The same defect found one step
    # later costs a listing in ten languages, which is what 2.1.0 shipped.
    FastlaneCore::UI.message("▸ Verifying release notes")
    verify_release_notes
  end

  # Local commit only. If anything below fails, recovery is one
  # `git reset --hard HEAD~1` — no public artifacts created yet.
  FastlaneCore::UI.message("▸ Creating local release commit")
  commit_release_local(version: new_version)

  # Build number is resolved from App Store Connect here, not from the project
  # file -- so the release commit above carries only the marketing version and
  # changelog, and a re-run after a failed archive picks the next free number
  # rather than reusing one. Resolved once and reused, so the number recorded
  # in the GitHub Release is the number that was actually built.
  FastlaneCore::UI.message("▸ Archiving")
  build_number = next_build_number(api_key: api_key)
  app_store_build_app(api_key: api_key, build_number: build_number)

  FastlaneCore::UI.message("▸ Uploading to App Store Connect")
  deliver(
    api_key: api_key,
    submit_for_review: submit,
    automatic_release: false,
    force: true,
    skip_metadata: false,
    skip_screenshots: false
  )
  FastlaneCore::UI.success("Delivered to App Store Connect")

  FastlaneCore::UI.message("▸ Verifying uploaded screenshots")
  verify_uploaded_screenshots

  # Point of no return passed: tag + push to origin.
  FastlaneCore::UI.message("▸ Finalizing release (tag + push + GitHub Release)")
  finalize_release(version: new_version, build_number: build_number)

  # After the tag, never before: see begin_next_development_version.
  FastlaneCore::UI.message("▸ Opening the next development version")
  next_version = begin_next_development_version(shipped_version: new_version)

  # Lane-level summary. Emoji used as semantic icons here, not decoration:
  # 📱 binary state, 🏷️ git tag state, ⏳ what to wait for next.
  FastlaneCore::UI.success(submit ? "🎉 Release deployed and submitted for review" : "Release deployed")
  FastlaneCore::UI.message("📱 Binary, metadata, and screenshots uploaded")
  FastlaneCore::UI.message("🏷️  Git tag v#{new_version} pushed to origin, GitHub Release published")
  FastlaneCore::UI.message("🔜 Project now on v#{next_version} for development") if next_version
  FastlaneCore::UI.message(submit ? "⏳ Apple will review within 24-48 hours" : "⏳ Check App Store Connect for build processing")

  new_version
end
