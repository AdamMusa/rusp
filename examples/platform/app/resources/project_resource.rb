# The public JSON shape of a project (Facet::Resource).
class ProjectResource < Facet::Resource
  attributes :id, :name
  attribute(:label) { |project| "#{project.name} (#{project.active ? "active" : "archived"})" }
  attribute :budget, if: ->(project) { project.active == true }
  attribute(:links) { |project| { "self" => "/api/projects/#{project.id}" } }
end

# With the owner-only fields on top (inherits the fields above).
class AdminProjectResource < ProjectResource
  attributes :created_at
end
