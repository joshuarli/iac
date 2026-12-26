##! What can be declared about Google's resources. A field that is not declared is null.
##! Made by tools/cloud_schema.xsh from revision 20261210 of Google's description. Do not edit it.

enum AccessConfigNetworkTier: Str {
  AccessConfigNetworkTier_FIXED_STANDARD = "FIXED_STANDARD",
  AccessConfigNetworkTier_PREMIUM = "PREMIUM",
  AccessConfigNetworkTier_STANDARD = "STANDARD",
  AccessConfigNetworkTier_STANDARD_OVERRIDES_FIXED_STANDARD = "STANDARD_OVERRIDES_FIXED_STANDARD",
}

enum AccessConfigType: Str {
  AccessConfigType_DIRECT_IPV6 = "DIRECT_IPV6",
  AccessConfigType_ONE_TO_ONE_NAT = "ONE_TO_ONE_NAT",
}

type AccessConfig = {
  name: Str?,
  networkTier: AccessConfigNetworkTier?,
  type: AccessConfigType?,
}

enum AttachedDiskMode: Str {
  AttachedDiskMode_READ_ONLY = "READ_ONLY",
  AttachedDiskMode_READ_WRITE = "READ_WRITE",
}

type AttachedDisk = {
  autoDelete: Bool?,
  boot: Bool?,
  deviceName: Str?,
  mode: AttachedDiskMode?,
  source: Str?,
}

## What can be declared about a resource of the kind Disk.
export type Disk = {
  description: Str?,
  guestOsFeatures: List[GuestOsFeature]?,
  labels: Map[Str]?,
  provisionedIops: Str?,
  provisionedThroughput: Str?,
  sizeGb: Str?,
  sourceImage: Str?,
  type: Str?,
}

type RunDuration = {
  seconds: Str?,
}

type FirewallAllowed = {
  IPProtocol: Str?,
  ports: List[Str]?,
}

type FirewallDenied = {
  IPProtocol: Str?,
  ports: List[Str]?,
}

enum FirewallDirection: Str {
  FirewallDirection_EGRESS = "EGRESS",
  FirewallDirection_INGRESS = "INGRESS",
}

## What can be declared about a resource of the kind Firewall.
export type Firewall = {
  allowed: List[FirewallAllowed]?,
  denied: List[FirewallDenied]?,
  description: Str?,
  destinationRanges: List[Str]?,
  direction: FirewallDirection?,
  disabled: Bool?,
  logConfig: FirewallLogConfig?,
  network: Str?,
  params: FirewallParams?,
  priority: Int?,
  sourceRanges: List[Str]?,
  sourceServiceAccounts: List[Str]?,
  sourceTags: List[Str]?,
  targetServiceAccounts: List[Str]?,
  targetTags: List[Str]?,
}

enum FirewallLogConfigMetadata: Str {
  FirewallLogConfigMetadata_EXCLUDE_ALL_METADATA = "EXCLUDE_ALL_METADATA",
  FirewallLogConfigMetadata_INCLUDE_ALL_METADATA = "INCLUDE_ALL_METADATA",
}

type FirewallLogConfig = {
  enable: Bool?,
  metadata: FirewallLogConfigMetadata?,
}

type FirewallParams = {
  resourceManagerTags: Map[Str]?,
}

enum GuestOsFeatureType: Str {
  GuestOsFeatureType_BARE_METAL_LINUX_COMPATIBLE = "BARE_METAL_LINUX_COMPATIBLE",
  GuestOsFeatureType_BMSAI_CAPABLE = "BMSAI_CAPABLE",
  GuestOsFeatureType_CCA_CAPABLE = "CCA_CAPABLE",
  GuestOsFeatureType_FEATURE_TYPE_UNSPECIFIED = "FEATURE_TYPE_UNSPECIFIED",
  GuestOsFeatureType_GVNIC = "GVNIC",
  GuestOsFeatureType_IDPF = "IDPF",
  GuestOsFeatureType_MULTI_IP_SUBNET = "MULTI_IP_SUBNET",
  GuestOsFeatureType_SECURE_BOOT = "SECURE_BOOT",
  GuestOsFeatureType_SEV_CAPABLE = "SEV_CAPABLE",
  GuestOsFeatureType_SEV_LIVE_MIGRATABLE = "SEV_LIVE_MIGRATABLE",
  GuestOsFeatureType_SEV_LIVE_MIGRATABLE_V2 = "SEV_LIVE_MIGRATABLE_V2",
  GuestOsFeatureType_SEV_SNP_CAPABLE = "SEV_SNP_CAPABLE",
  GuestOsFeatureType_SNP_SVSM_CAPABLE = "SNP_SVSM_CAPABLE",
  GuestOsFeatureType_SUSPEND_SAFE_FPR = "SUSPEND_SAFE_FPR",
  GuestOsFeatureType_TDX_CAPABLE = "TDX_CAPABLE",
  GuestOsFeatureType_UEFI_COMPATIBLE = "UEFI_COMPATIBLE",
  GuestOsFeatureType_VIRTIO_SCSI_MULTIQUEUE = "VIRTIO_SCSI_MULTIQUEUE",
  GuestOsFeatureType_WINDOWS = "WINDOWS",
}

type GuestOsFeature = {
  type: GuestOsFeatureType?,
}

enum ImageArchitecture: Str {
  ImageArchitecture_ARCHITECTURE_UNSPECIFIED = "ARCHITECTURE_UNSPECIFIED",
  ImageArchitecture_ARM64 = "ARM64",
  ImageArchitecture_X86_64 = "X86_64",
}

enum ImageRawDiskContainerType: Str {
  ImageRawDiskContainerType_TAR = "TAR",
}

type ImageRawDisk = {
  containerType: ImageRawDiskContainerType?,
  sha1Checksum: Str?,
  source: Str?,
}

## What can be declared about a resource of the kind Image.
export type Image = {
  architecture: ImageArchitecture?,
  description: Str?,
  family: Str?,
  guestOsFeatures: List[GuestOsFeature]?,
  labels: Map[Str]?,
  rawDisk: ImageRawDisk?,
  storageLocations: List[Str]?,
}

## What can be declared about a resource of the kind Instance.
export type Instance = {
  canIpForward: Bool?,
  deletionProtection: Bool?,
  description: Str?,
  disks: List[AttachedDisk]?,
  hostname: Str?,
  labels: Map[Str]?,
  machineType: Str?,
  metadata: Metadata?,
  networkInterfaces: List[NetworkInterface]?,
  scheduling: Scheduling?,
  serviceAccounts: List[ServiceAccount]?,
  shieldedInstanceConfig: ShieldedInstanceConfig?,
  tags: Tags?,
}

type MetadataItems = {
  key: Str?,
  value: Str?,
}

type Metadata = {
  items: List[MetadataItems]?,
}

enum NetworkNetworkFirewallPolicyEnforcementOrder: Str {
  NetworkNetworkFirewallPolicyEnforcementOrder_AFTER_CLASSIC_FIREWALL = "AFTER_CLASSIC_FIREWALL",
  NetworkNetworkFirewallPolicyEnforcementOrder_BEFORE_CLASSIC_FIREWALL = "BEFORE_CLASSIC_FIREWALL",
}

## What can be declared about a resource of the kind Network.
export type Network = {
  IPv4Range: Str?,
  autoCreateSubnetworks: Bool?,
  description: Str?,
  enableUlaInternalIpv6: Bool?,
  internalIpv6Range: Str?,
  mtu: Int?,
  networkFirewallPolicyEnforcementOrder: NetworkNetworkFirewallPolicyEnforcementOrder?,
  networkProfile: Str?,
  params: NetworkParams?,
  routingConfig: NetworkRoutingConfig?,
}

enum NetworkInterfaceNicType: Str {
  NetworkInterfaceNicType_GVNIC = "GVNIC",
  NetworkInterfaceNicType_IDPF = "IDPF",
  NetworkInterfaceNicType_IRDMA = "IRDMA",
  NetworkInterfaceNicType_MRDMA = "MRDMA",
  NetworkInterfaceNicType_UNSPECIFIED_NIC_TYPE = "UNSPECIFIED_NIC_TYPE",
  NetworkInterfaceNicType_VIRTIO_NET = "VIRTIO_NET",
}

enum NetworkInterfaceStackType: Str {
  NetworkInterfaceStackType_IPV4_IPV6 = "IPV4_IPV6",
  NetworkInterfaceStackType_IPV4_ONLY = "IPV4_ONLY",
  NetworkInterfaceStackType_IPV6_ONLY = "IPV6_ONLY",
}

type NetworkInterface = {
  accessConfigs: List[AccessConfig]?,
  ipv6AccessConfigs: List[AccessConfig]?,
  network: Str?,
  networkIP: Str?,
  nicType: NetworkInterfaceNicType?,
  stackType: NetworkInterfaceStackType?,
  subnetwork: Str?,
}

type NetworkParams = {
  resourceManagerTags: Map[Str]?,
}

enum NetworkRoutingConfigBgpBestPathSelectionMode: Str {
  NetworkRoutingConfigBgpBestPathSelectionMode_LEGACY = "LEGACY",
  NetworkRoutingConfigBgpBestPathSelectionMode_STANDARD = "STANDARD",
}

enum NetworkRoutingConfigBgpInterRegionCost: Str {
  NetworkRoutingConfigBgpInterRegionCost_ADD_COST_TO_MED = "ADD_COST_TO_MED",
  NetworkRoutingConfigBgpInterRegionCost_DEFAULT = "DEFAULT",
}

enum NetworkRoutingConfigRoutingMode: Str {
  NetworkRoutingConfigRoutingMode_GLOBAL = "GLOBAL",
  NetworkRoutingConfigRoutingMode_REGIONAL = "REGIONAL",
}

type NetworkRoutingConfig = {
  bgpAlwaysCompareMed: Bool?,
  bgpBestPathSelectionMode: NetworkRoutingConfigBgpBestPathSelectionMode?,
  bgpInterRegionCost: NetworkRoutingConfigBgpInterRegionCost?,
  routingMode: NetworkRoutingConfigRoutingMode?,
}

enum SchedulingInstanceTerminationAction: Str {
  SchedulingInstanceTerminationAction_DELETE = "DELETE",
  SchedulingInstanceTerminationAction_INSTANCE_TERMINATION_ACTION_UNSPECIFIED = "INSTANCE_TERMINATION_ACTION_UNSPECIFIED",
  SchedulingInstanceTerminationAction_STOP = "STOP",
}

enum SchedulingOnHostMaintenance: Str {
  SchedulingOnHostMaintenance_MIGRATE = "MIGRATE",
  SchedulingOnHostMaintenance_TERMINATE = "TERMINATE",
}

enum SchedulingProvisioningModel: Str {
  SchedulingProvisioningModel_FLEX_START = "FLEX_START",
  SchedulingProvisioningModel_RESERVATION_BOUND = "RESERVATION_BOUND",
  SchedulingProvisioningModel_SPOT = "SPOT",
  SchedulingProvisioningModel_STANDARD = "STANDARD",
}

type Scheduling = {
  automaticRestart: Bool?,
  instanceTerminationAction: SchedulingInstanceTerminationAction?,
  maxRunDuration: RunDuration?,
  onHostMaintenance: SchedulingOnHostMaintenance?,
  preemptible: Bool?,
  provisioningModel: SchedulingProvisioningModel?,
}

type ServiceAccount = {
  email: Str?,
  scopes: List[Str]?,
}

type ShieldedInstanceConfig = {
  enableIntegrityMonitoring: Bool?,
  enableSecureBoot: Bool?,
  enableVtpm: Bool?,
}

enum SubnetworkIpv6AccessType: Str {
  SubnetworkIpv6AccessType_EXTERNAL = "EXTERNAL",
  SubnetworkIpv6AccessType_INTERNAL = "INTERNAL",
}

enum SubnetworkStackType: Str {
  SubnetworkStackType_IPV4_IPV6 = "IPV4_IPV6",
  SubnetworkStackType_IPV4_ONLY = "IPV4_ONLY",
  SubnetworkStackType_IPV6_ONLY = "IPV6_ONLY",
}

## What can be declared about a resource of the kind Subnetwork.
export type Subnetwork = {
  description: Str?,
  ipCidrRange: Str?,
  ipv6AccessType: SubnetworkIpv6AccessType?,
  network: Str?,
  privateIpGoogleAccess: Bool?,
  secondaryIpRanges: List[SubnetworkSecondaryRange]?,
  stackType: SubnetworkStackType?,
}

enum SubnetworkSecondaryRangeIpVersion: Str {
  SubnetworkSecondaryRangeIpVersion_IPV4 = "IPV4",
  SubnetworkSecondaryRangeIpVersion_IPV6 = "IPV6",
  SubnetworkSecondaryRangeIpVersion_IP_VERSION_UNSPECIFIED = "IP_VERSION_UNSPECIFIED",
}

type SubnetworkSecondaryRange = {
  ipCidrRange: Str?,
  ipCollection: Str?,
  ipVersion: SubnetworkSecondaryRangeIpVersion?,
  rangeName: Str?,
  reservedInternalRange: Str?,
}

type Tags = {
  items: List[Str]?,
}
