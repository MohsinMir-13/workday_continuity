Pod::Spec.new do |s|
  s.name             = 'workday_local_storage'
  s.version          = '0.1.0'
  s.summary          = 'Native local-storage controls for Workday Continuity.'
  s.homepage         = 'https://example.invalid/workday_local_storage'
  s.license          = { :type => 'Proprietary' }
  s.author           = 'Workday Continuity'
  s.source           = { :path => '.' }
  s.source_files     = 'workday_local_storage/Sources/workday_local_storage/**/*.swift'
  s.dependency 'FlutterMacOS'
  s.platform = :osx, '10.15'
  s.swift_version    = '5.0'
end
