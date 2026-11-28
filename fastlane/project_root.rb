# project_root.rb
# In its own file so the Ruby test suite can load it without fastlane: the
# screenshot gate resolves its directory through it, and the default lookup is
# what production uses, so it is what the tests exercise (#238).

# Resolve the repository root by looking for a file known to live there.
#
# fastlane runs with Dir.pwd at either the repo root or fastlane/ depending on
# how it was invoked, so no fixed relative path is safe. Every caller that
# needs a repo-relative file goes through this rather than guessing -- guessing
# is how a working check reports a false failure (conventions/shared-rule-single-source.md).
def project_root(marker)
  ['..', '.'].map { |d| File.expand_path(d, Dir.pwd) }
             .find { |d| File.exist?(File.join(d, marker)) }
end
