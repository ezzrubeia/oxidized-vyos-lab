require 'json'

module DashboardLanguage
  CATALOG = JSON.parse(File.read(File.join(__dir__, 'locales', 'ar.json'), encoding: 'UTF-8')).freeze
  LABELS = CATALOG.fetch('labels').freeze
  LEGACY_LABELS = CATALOG.fetch('legacy_labels').freeze

  def self.text(message, english:, **values)
    localized = english ? message : LABELS.fetch(message, message)
    values.empty? ? localized : format(localized, values)
  end

  def self.english_label(label)
    LEGACY_LABELS.fetch(label, label)
  end
end
