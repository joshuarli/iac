##! Let Azure make several resources from one request, in the order that they need and also if nobody waits for them:
##! https://learn.microsoft.com/en-us/azure/azure-resource-manager/templates/overview

use azure_api

const SCHEMA = "https://schema.management.azure.com/schemas/2019-04-01/deploymentTemplate.json#"
# Another request for the same names has come first. Its end is waited for.
const ACTIVE = ["DeploymentActive", "DeploymentActiveAndUneditable"]

## A resource in a template. Texts that begin with a bracket are expressions, so nothing from outside may be put in one:
## https://learn.microsoft.com/en-us/azure/azure-resource-manager/templates/template-expressions
export pure resource(kind: Str, name: Str, region: Str, purpose: Str, after: List[Str], fields: Map[Any]) -> Map[Any] {
  {type: kind, apiVersion: azure_api.version(kind), name: name, location: region, tags: {[azure_api.TAG]: purpose}, dependsOn: after, ...fields}
}

## The ID of a resource in a group.
export pure id(access: azure_api.Access, group: Str, kind: Str, name: Str) -> Str {
  let parts = kind.split("/")
  let names = name.split("/")
  f"{azure_api.group_path(access, group)}/providers/{parts[0]}/{[f"{parts[index + 1]}/{names[index]}" for index in range(names.len())].join("/")}"
}

pure path_of(place: azure_api.Place, group: Str, name: Str) -> Str {
  id(place.access, group, "Microsoft.Resources/deployments", name)
}

## What Azure knows of the resources that were to be made under a name, or null.
export proc known(place: azure_api.Place, group: Str, name: Str) -> Result[Any, Error] {
  azure_api.look(place, f"looking for what was to be made in {group}", path_of(place, group, name))
}

## Ask for resources. What is there already is changed to what is asked for, so this can be repeated. A `secret` is a parameter that Azure does not keep.
export proc ask(place: azure_api.Place, group: Str, name: Str, resources: List[Map[Any]], secret: Map[Str]) -> Result[Unit, Error] {
  let template: Map[Any] = {
    "$schema": SCHEMA, contentVersion: "1.0.0.0", parameters: {[key]: {type: "secureString"} for key in secret.keys()}, resources: resources,
  }
  let properties: Map[Any] = {mode: "Incremental", template: template, parameters: {[key]: {value: value} for {key, value} in secret}}
  if let Err(failure) = azure_api.begin(place, f"asking for what is needed in {group}", "PUT", path_of(place, group, name), body: {properties: properties}) {
    return Err(failure) unless true in [code in ACTIVE for code in azure_api.codes_of(failure)]
  }
}

## Wait until all of it is there.
export proc ready(place: azure_api.Place, group: Str, name: Str) -> Result[Unit, Error] {
  let _ = azure_api.settled(place, f"making what is needed in {group}", path_of(place, group, name))?
}
