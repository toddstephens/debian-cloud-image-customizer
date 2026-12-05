# **Example Usage**

- Interactive mode (prompts for networking, IPv6, and password):

```
```
sudo ./create-overlay-image.sh \
  -b /var/lib/libvirt/images/debian-13-template.qcow2 \
  -o /var/lib/libvirt/images/web01.qcow2 \
  -u sysadmin
```

- DHCP with IPv6 disabled:

```
sudo ./create-overlay-image.sh \
  -b /var/lib/libvirt/images/debian-13-template.qcow2 \
  -o /var/lib/libvirt/images/app01.qcow2 \
  -u sysadmin \
  -n dhcp \
  --disable-ipv6
```

- Static IPv4 with custom UID and IPv6 disabled:

```
sudo ./create-overlay-image.sh \
  -b /var/lib/libvirt/images/debian-13-template.qcow2 \
  -o /var/lib/libvirt/images/db01.qcow2 \
  -u sysadmin --uid 1050 \
  -n static \
  --ip 192.168.122.50/24 \
  --gw 192.168.122.1 \
  --dns "1.1.1.1,9.9.9.9" \
  --disable-ipv6
```

## **How the Debian 13 Networking & Security Logic Works**
- Automatic Netplan vs. ```ifupdown``` handling: Official Debian 13 cloud QCOW2 images (generic, genericcloud, nocloud) manage interfaces via /etc/netplan/ and systemd-networkd, whereas standard Debian server installs typically use /etc/network/interfaces. On Netplan images, the script writes /etc/cloud/cloud.cfg.d/99-disable-network-config.cfg so cloud-init does not overwrite your static IP on first boot, removes conflicting default YAML files, and matches e* by default so VirtIO interfaces (enp1s0, ens3, or eth0) come up without hardcoding a bus name. On ifupdown images, the interface defaults to enp1s0 (override with -i ens3 if your libvirt VM uses an older i440fx machine type).

- Two-layer IPv6 disabling: Debian 13 no longer includes /etc/sysctl.conf by default, so persistent kernel settings belong in /etc/sysctl.d/99-disable-ipv6.conf. For Netplan images, the script also sets dhcp6: false, accept-ra: false, and link-local: [] so systemd-networkd does not re-enable IPv6 Router Advertisements or link-local addresses when bringing the interface online.

- Password and ps protection: Instead of passing password:PLAINTEXT on the virt-customize command line—which exposes credentials to local users inspecting process arguments—the script writes the read -s input to a 0600 temporary file (file:$PW_FILE) and deletes it automatically via an EXIT trap.

- Unique DHCP leases across overlays: Truncating /etc/machine-id forces systemd to generate a fresh machine ID when the new VM first boots, preventing multiple DHCP overlays created from the same template from receiving duplicate IPv4 leases.
