require "tmpdir"
require_relative "../Scripts/version"

def rejects
  yield
  raise "Expected invalid release to fail"
rescue SystemExit => e
  raise if e.success?
end

Dir.mktmpdir do |dir|
  Dir.chdir(dir) do
    Dir.mkdir("docs")
    Dir.mkdir("docs/release-notes")
    rejects { release_version("v1.2.3", ".") }
    rejects { release_version("v1.2.3-rc.1", ".") }
    File.write("docs/release-notes/v1.2.3-beta.1.md", "Notes")
    raise unless release_version("v1.2.3-beta.1", ".") == "1.2.3-beta.1"
    validate_order("1.2.3-beta.1", 1, ".")
    File.write("docs/appcast_beta.xml", "<sparkle:version>14</sparkle:version><sparkle:shortVersionString>1.2.3-beta.9</sparkle:shortVersionString>")
    rejects { validate_order("1.2.3", 14, ".") }
    rejects { validate_order("1.2.3-beta.8", 15, ".") }
    validate_order("1.2.3-beta.10", 15, ".")
    validate_order("1.2.3", 15, ".")
    File.write("docs/appcast.xml", "broken")
    rejects { validate_order("1.3.0", 16, ".") }
  end
end
puts "Release validation passed"
