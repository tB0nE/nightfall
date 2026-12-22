extends SceneTree

func _init():
	var hosts := [
		{"id": 0, "server_unique_id": "AAA", "localaddress": "192.168.1.5", "usb_address": ""},
		{"id": 1, "server_unique_id": "BBB", "localaddress": "192.168.1.6", "usb_address": "fe80::1%usb0"},
	]
	# A PC paired over Wi-Fi learns its address on the cable.
	assert(SettingsController.usb_host_to_update(hosts, "fe80::2%usb0", "AAA") == 0)
	# Already known at this address: nothing to save.
	assert(SettingsController.usb_host_to_update(hosts, "fe80::1%usb0", "BBB") == -1)
	# Its address on the cable changed.
	assert(SettingsController.usb_host_to_update(hosts, "fe80::9%usb0", "BBB") == 1)
	# An unknown PC, or one that didn't say who it is.
	assert(SettingsController.usb_host_to_update(hosts, "fe80::3%usb0", "CCC") == -1)
	assert(SettingsController.usb_host_to_update(hosts, "fe80::3%usb0", "") == -1)

	assert(StreamManager.pair_failure_message("fe80::1", "Network Error").contains("address_family = both"))
	assert(StreamManager.pair_failure_message("192.168.1.5", "Timed out") == "Pairing failed: Timed out")
	# A failed connection names the fix only when the cable is up and this PC
	# was never found on it.
	assert(SettingsController.usb_link_hint_for(true, "").contains("address_family = both"))
	assert(SettingsController.usb_link_hint_for(true, "fe80::1%usb0") == "")
	assert(SettingsController.usb_link_hint_for(false, "") == "")
	# A host that rejects the saved pairing is paired again over the cable
	# while USB Link is up and it was found there; the network may be off.
	assert(StreamManager.repair_address(hosts[1], true) == "fe80::1%usb0")
	assert(StreamManager.repair_address(hosts[1], false) == "192.168.1.6")
	assert(StreamManager.repair_address(hosts[0], true) == "192.168.1.5")
	# Meteor's URLs: IPv6 in brackets, a zoned link-local address escaped.
	assert(MeteorClient.url_for("fe80::1%usb0", 47900, "/meteor/host-status") == "http://[fe80::1%25usb0]:47900/meteor/host-status")
	assert(MeteorClient.url_for("2001:db8::1", 47900, "/meteor") == "http://[2001:db8::1]:47900/meteor")
	assert(MeteorClient.url_for("10.0.0.13", 47900, "/meteor/virtual") == "http://10.0.0.13:47900/meteor/virtual")
	# The status line names the address in use, not what was typed.
	assert(StreamManager.status_address("fe80::1%usb0", "10.0.0.13") == "USB Link")
	assert(StreamManager.status_address("10.0.0.13", "fe80::1%usb0") == "10.0.0.13")
	assert(StreamManager.status_address("", "10.0.0.13") == "10.0.0.13")
	assert(StreamManager.status_address("", "") == "?")
	print("All usb_link tests passed")
	quit()
