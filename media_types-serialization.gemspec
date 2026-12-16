
lib = File.expand_path('../lib', __FILE__)
$LOAD_PATH.unshift(lib) unless $LOAD_PATH.include?(lib)
require 'media_types/serialization/version'

Gem::Specification.new do |spec|
  spec.name          = 'media_types-serialization'
  spec.version       = MediaTypes::Serialization::VERSION
  spec.authors       = ['Derk-Jan Karrenbeld', 'Max Maton']
  spec.email         = ['derk-jan@xpbytes.com', 'max@delftsolutions.nl']

  spec.summary       = 'Add media types supported serialization using your favourite serializer'
  spec.homepage      = 'https://github.com/XPBytes/media_types-serialization'
  spec.license       = 'MIT'

  # Prevent pushing this gem to RubyGems.org. To allow pushes either set the 'allowed_push_host'
  # to allow pushing to a single host or delete this section to allow pushing to any host.
  if spec.respond_to?(:metadata)
    # spec.metadata['allowed_push_host'] = 'TODO: Set to 'http://mygemserver.com''

    spec.metadata['homepage_uri'] = spec.homepage
    spec.metadata['source_code_uri'] = spec.homepage
    spec.metadata['changelog_uri'] = spec.homepage + '/blob/master/CHANGELOG.md'
  else
    raise 'RubyGems 2.0 or newer is required to protect against ' \
      'public gem pushes.'
  end

  # Ship only the library and its documentation: the files under lib/ that are in git, plus the
  # README, LICENSE and CHANGELOG. Everything else (CI, editor settings, tests) stays out of the gem
  # and so out of the Debian source package that gem2deb makes from it.
  spec.files         = Dir.chdir(File.expand_path('..', __FILE__)) do
    `git ls-files -z -- lib README.md LICENSE.txt CHANGELOG.md`.split("\x0")
  end
  spec.bindir        = 'exe'
  spec.executables   = spec.files.grep(%r{^exe/}) { |f| File.basename(f) }
  spec.require_paths = ['lib']

  spec.add_dependency 'actionpack', '>= 6.1.7.10'
  spec.add_dependency 'activesupport', '>= 6.1.7.10'
  spec.add_dependency 'media_types', '>= 2.2.3', '< 3.0.0'

  spec.add_development_dependency 'awesome_print'
  spec.add_development_dependency 'bundler'
  spec.add_development_dependency 'rake', '~> 13.0'
  spec.add_development_dependency 'minitest', '~> 5.17'
  spec.add_development_dependency 'oj'
end
