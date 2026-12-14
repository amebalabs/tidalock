# Tag validation and feed ordering run before any credentials are loaded.
require "rubygems"

def release_version(tag, root)
  abort "Expected vX.Y.Z or vX.Y.Z-beta.N" unless tag.match?(/\Av\d+\.\d+\.\d+(-beta\.\d+)?\z/)
  version = tag.delete_prefix("v")
  notes = File.join(root, "docs/release-notes/#{tag}.md")
  abort "Missing release notes in #{notes}" unless File.file?(notes) && !File.read(notes).strip.empty?
  version
end

def validate_order(version, build, root)
  %w[appcast.xml appcast_beta.xml].each do |name|
    path = File.join(root, "docs", name)
    next unless File.exist?(path)
    xml = File.read(path)
    current = xml[%r{<sparkle:shortVersionString>([^<]+)</sparkle:shortVersionString>}, 1]
    number = xml[%r{<sparkle:version>(\d+)</sparkle:version>}, 1]
    abort "Malformed #{name}" unless current && number
    abort "Build must be newer than #{name}" unless build > Integer(number)
    abort "Version must be newer than #{current}" unless Gem::Version.new(version) > Gem::Version.new(current)
  end
end

if $PROGRAM_NAME == __FILE__
  version = release_version(ARGV.fetch(0), ".")
  validate_order(version, Integer(ARGV.fetch(1)), ARGV.fetch(2))
  puts version
end
