#include "computer_manager.h"
#include <Limelight.h>
#include <godot_cpp/classes/file_access.hpp>
#include <godot_cpp/classes/node.hpp>
#include <godot_cpp/classes/marshalls.hpp>
#include <godot_cpp/classes/project_settings.hpp>
#include <godot_cpp/core/class_db.hpp>
#include <godot_cpp/variant/utility_functions.hpp>

#include "nf_log.h"
#include "network/usb_link_bridge.h"

#include <thread>
#include <chrono>

using namespace godot;

NightfallComputerManager::NightfallComputerManager() {
    owns_requester = false;
}

NightfallComputerManager::~NightfallComputerManager() {
}

void NightfallComputerManager::set_config_manager(Object *cm) {
    NightfallConfigManager *casted = Object::cast_to<NightfallConfigManager>(cm);
    if (casted) {
        config_manager = Ref<NightfallConfigManager>(casted);
    } else {
        config_manager.unref();
    }
    // The `unique_id` member is otherwise only populated by start_pair() -
    // every other URL builder (establish_stream(), get_app_list(),
    // fetch_display_manifest(), etc.) reads it directly rather than calling
    // _get_unique_id(), so reconnecting to an already-paired host without
    // re-pairing first sent "uniqueid=" blank. Some endpoints (display
    // manifest) tolerated that; /serverinfo did not and hung until timeout.
    // Populate it here, as soon as config_manager (which _get_unique_id()
    // needs to load/persist the real id) is available - not in the
    // constructor, which runs before set_config_manager() is ever called.
    if (config_manager.is_valid()) {
        unique_id = _get_unique_id();
    }
}

void NightfallComputerManager::set_http_requester(Object *req) {
    http_requester = Object::cast_to<HttpRequester>(req);
    owns_requester = false;
}

void NightfallComputerManager::set_parent_node(Node *node) {
    parent_node_ = node;
}

String NightfallComputerManager::start_pair(String ip, int port) {
    NF_LOG("NightfallPair", "start_pair called: ip=%s port=%d config_valid=%d", ip.utf8().get_data(), port, config_manager.is_valid());
    if (!config_manager.is_valid()) return "";

    _reset_pairing();
    pair_ip = ip;
    pair_port = port;
    pair_https_port = cached_https_ports.get(ip, 47984);
    unique_id = _get_unique_id();
    current_uuid = _get_uuid();
    NF_LOG("NightfallPair", "unique_id=%s uuid=%s https_port=%d", unique_id.utf8().get_data(), current_uuid.utf8().get_data(), (int)pair_https_port);

    int pin_val = UtilityFunctions::randi() % 10000;
    pair_pin = String::num_int64(pin_val).pad_zeros(4);

    pair_salt = _generate_random_bytes(16);
    pair_aes_key = _calculate_aes_key(pair_salt, pair_pin);

    pair_start_time = std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::steady_clock::now().time_since_epoch()).count();
    pair_state = PAIR_STAGE_0_PREFLIGHT;
    NF_LOG("NightfallPair", "Pairing starting with generated PIN");
    _step_pair();

    return pair_pin;
}

void NightfallComputerManager::_step_pair() {
    NF_LOG("NightfallPair", "_step_pair: state=%d", (int)pair_state);
    if (pair_state == PAIR_IDLE || pair_state == PAIR_FINISHED || pair_state == PAIR_ERROR)
        return;

    is_requesting = true;
    String base_url = "http://" + _bracket_host(pair_ip) + ":" + String::num_int64(pair_port) + "/pair";
	String common_params = "uniqueid=" + unique_id + "&uuid=" + current_uuid + "&devicename=nightfall";

    Dictionary ssl_opts;

    switch (pair_state) {
        case PAIR_STAGE_0_PREFLIGHT: {
            String url = "http://" + _bracket_host(pair_ip) + ":" + String::num_int64(pair_port) + "/serverinfo?uniqueid=" + unique_id + "&uuid=" + current_uuid;
            http_requester->request(url, "GET", PackedByteArray(), Dictionary(), Dictionary(), callable_mp(this, &NightfallComputerManager::_on_pair_request_completed).bind(0, pair_generation), 120000);
            break;
        }
        case PAIR_STAGE_1_GET_CERT: {
            Dictionary keys = config_manager->get_client_keys();
            String client_cert_pem = keys["certificate"];
            PackedByteArray cert_bytes = client_cert_pem.to_utf8_buffer();

            // Sunshine/Apollo hosts hold this specific request open with NO
            // response at all until the PIN is entered on the host's own web
            // UI/tray (confirmed directly against Apollo's nvhttp.cpp:
            // ptr->second.async_insert_pin.response = std::move(response);
            // fg.disable(); return; - a genuine long-poll, not a slow
            // server). Every other pairing stage here uses a fixed 120s
            // CURLOPT_TIMEOUT_MS (the request's TOTAL time, not idle time),
            // which silently aborted this exact stage for anyone who took
            // longer than 2 minutes to find the host's pairing UI and type
            // the PIN in - a real cause of "pairing never completes"/
            // "can't connect" reports. 0 = no timeout, matching
            // moonlight-android-xr's PairingManager.java, which explicitly
            // uses a zero-read-timeout OkHttpClient for this exact call
            // ("This doesn't have a read timeout because the user must
            // enter the PIN before the server responds"). Every OTHER stage
            // keeps its 120000ms cap - only this one, PIN-entry-blocking
            // stage needs to be unbounded.
            String url = base_url + "?" + common_params + "&phrase=getservercert&salt=" + _bytes_to_hex(pair_salt) + "&clientcert=" + _bytes_to_hex(cert_bytes);
            http_requester->request(url, "GET", PackedByteArray(), Dictionary(), ssl_opts, callable_mp(this, &NightfallComputerManager::_on_pair_request_completed).bind(1, pair_generation), 0);
            break;
        }
        case PAIR_STAGE_2_CLIENT_CHALLENGE: {
            client_secret_random = _generate_random_bytes(16);
            PackedByteArray challenge_enc = _encrypt_aes_ecb(client_secret_random, pair_aes_key);

            String url = base_url + "?" + common_params + "&clientchallenge=" + _bytes_to_hex(challenge_enc);
            http_requester->request(url, "GET", PackedByteArray(), Dictionary(), ssl_opts, callable_mp(this, &NightfallComputerManager::_on_pair_request_completed).bind(2, pair_generation), 120000);
            break;
        }
        case PAIR_STAGE_3_SERVER_RESPONSE: {
            Dictionary keys = config_manager->get_client_keys();
            String cert_clean = String(keys["certificate"]).replace("-----BEGIN CERTIFICATE-----", "").replace("-----END CERTIFICATE-----", "").replace("\n", "").replace("\r", "");
            PackedByteArray cert_der = Marshalls::get_singleton()->base64_to_raw(cert_clean);
            PackedByteArray cert_sig = _extract_signature_from_der(cert_der);

            client_pairing_secret = _generate_random_bytes(16);

            PackedByteArray payload;
            payload.append_array(server_challenge);
            payload.append_array(cert_sig);
            payload.append_array(client_pairing_secret);

            PackedByteArray hash = _sha256(payload);
            PackedByteArray hash_enc = _encrypt_aes_ecb(hash, pair_aes_key);

            String url = base_url + "?" + common_params + "&serverchallengeresp=" + _bytes_to_hex(hash_enc);
            http_requester->request(url, "GET", PackedByteArray(), Dictionary(), ssl_opts, callable_mp(this, &NightfallComputerManager::_on_pair_request_completed).bind(3, pair_generation), 120000);
            break;
        }
        case PAIR_STAGE_4_CLIENT_SECRET: {
            PackedByteArray signature = _sign_data(client_pairing_secret);
            PackedByteArray payload = client_pairing_secret;
            payload.append_array(signature);

            String url = base_url + "?" + common_params + "&clientpairingsecret=" + _bytes_to_hex(payload);
            http_requester->request(url, "GET", PackedByteArray(), Dictionary(), ssl_opts, callable_mp(this, &NightfallComputerManager::_on_pair_request_completed).bind(4, pair_generation), 120000);
            break;
        }
        case PAIR_STAGE_5_HTTPS_CHALLENGE: {
            String https_url = "https://" + _bracket_host(pair_ip) + ":" + String::num_int64(pair_https_port) + "/pair";
            String url = https_url + "?" + common_params + "&phrase=pairchallenge";

            Dictionary stage5_ssl_opts = _get_ssl_options();
            http_requester->request(url, "GET", PackedByteArray(), Dictionary(), stage5_ssl_opts, callable_mp(this, &NightfallComputerManager::_on_pair_request_completed).bind(5, pair_generation), 120000);
            break;
        }
        default:
            break;
    }
}

void NightfallComputerManager::_on_pair_request_completed(int code, PackedByteArray body, Dictionary headers, String error, int step, uint64_t generation) {
    if (generation != pair_generation || pair_state == PAIR_IDLE || pair_state == PAIR_FINISHED || pair_state == PAIR_ERROR) return;
    NF_LOG("NightfallPair", "_on_pair_request_completed: step=%d code=%d body_len=%d error=%s", step, code, body.size(), error.utf8().get_data());
    is_requesting = false;
    bool failed = false;
    String fail_msg;

    if (code <= 0 || code >= 400) {
        failed = true;
        fail_msg = "Network Error (" + String::num_int64(code) + "): " + error;
    }

    String xml;
    // HTTP serverinfo identifies a server but cannot prove that our saved
    // client certificate remains authorized. Sunshine only supplies PairStatus
    // on authenticated HTTPS. A reset host must get the PIN flow again.
    if (step == 6 && code > 0) {
        xml = body.get_string_from_utf8();
        if (code == 200 && _extract_xml_value(xml, "PairStatus") == "1" &&
                _extract_xml_value(xml, "uniqueid") == server_unique_id) {
            pair_state = PAIR_FINISHED;
            NF_LOG("NightfallPair", "Saved pairing verified over HTTPS");
            if (parent_node_) { parent_node_->call("_on_pair_completed", true, "Already paired"); }
            return;
        }
        if (code == 200 || code == 401 || code == 403) {
            NF_LOG("NightfallPair", "Saved pairing rejected; requesting a new PIN pairing without removing host history");
            pair_state = PAIR_STAGE_1_GET_CERT;
            _step_pair();
            return;
        }
    }
    bool is_paired = false;
    if (!failed) {
        xml = body.get_string_from_utf8();
        if (step == 0) {
            is_paired = _extract_xml_value(xml, "PairStatus") == "1";
        } else {
            is_paired = _extract_xml_value(xml, "paired") == "1";
        }

        if (!is_paired && step != 1 && step != 0) {
            if (step >= 2 && step <= 4) {
                uint64_t now = std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::steady_clock::now().time_since_epoch()).count();
                uint64_t elapsed = now - pair_start_time;
                if (elapsed < 120000) {
                    NF_LOG("NightfallPair", "PIN not yet entered on host (step %d, elapsed %dms), retrying in 1s...", step, (int)elapsed);
                    _schedule_retry(step);
                    return;
                }
                failed = true;
                fail_msg = "Pairing timed out after 120s - PIN was not entered on the host";
            } else {
                failed = true;
                fail_msg = _extract_xml_value(xml, "status_message");
                if (fail_msg.is_empty())
                    fail_msg = "Pairing failed at step " + String::num_int64(step);
            }
        }
    }

    if (failed) {
        NF_LOG("NightfallPair", "Pair FAILED at step %d: %s", step, fail_msg.utf8().get_data());
        // Failure to verify an existing pairing (e.g. a timeout) must not
        // revoke it. Only abort an actual, partially completed PIN exchange.
        if (step >= 1 && step <= 5) {
            String uuid = _get_uuid();
            String url = "http://" + _bracket_host(pair_ip) + ":" + String::num_int64(pair_port) + "/unpair?uniqueid=" + unique_id + "&uuid=" + uuid;
            http_requester->request(url, "GET", PackedByteArray(), Dictionary(), Dictionary(), Callable());
        }

        pair_state = PAIR_ERROR;
        if (parent_node_) { parent_node_->call("_on_pair_completed", false, fail_msg); }
        return;
    }

    switch (step) {
        case 0: {
            server_unique_id = _extract_xml_value(xml, "uniqueid");
            String https_port_str = _extract_xml_value(xml, "HttpsPort");
            if (!https_port_str.is_empty()) {
                pair_https_port = https_port_str.to_int();
                cached_https_ports[pair_ip] = pair_https_port;
            }

            String mac = _extract_xml_value(xml, "mac");
            if (!mac.is_empty() && mac != "00:00:00:00:00:00") {
                pair_mac = mac;
            }

            bool known_and_paired = false;
            if (!server_unique_id.is_empty()) {
                Array hosts = config_manager->get_hosts();
                for (int i = 0; i < hosts.size(); i++) {
                    Dictionary h = hosts[i];
                    if (h.get("server_unique_id", "") == server_unique_id) {
                        known_and_paired = true;
                        // Same machine reached another way: record the USB
                        // and network addresses separately so neither
                        // overwrites the other.
                        String field = _is_link_local(pair_ip) ? "usb_address" : "localaddress";
                        if (h.get(field, "") != pair_ip) {
                            Dictionary update_data;
                            update_data[field] = pair_ip;
                            config_manager->update_host(h["id"], update_data);
                        }
                        if ((int)h.get("http_port", 47989) != pair_port) {
                            Dictionary update_data;
                            update_data["http_port"] = pair_port;
                            config_manager->update_host(h["id"], update_data);
                        }
                        if ((int)h.get("https_port", 47984) != pair_https_port) {
                            Dictionary update_data;
                            update_data["https_port"] = pair_https_port;
                            config_manager->update_host(h["id"], update_data);
                        }
                        if (!pair_mac.is_empty() && h.get("mac", "") != pair_mac) {
                            Dictionary update_data;
                            update_data["mac"] = pair_mac;
                            config_manager->update_host(h["id"], update_data);
                        }
                        break;
                    }
                }
            }

            if (known_and_paired) {
                String url = "https://" + _bracket_host(pair_ip) + ":" + String::num_int64(pair_https_port) +
                    "/serverinfo?uniqueid=" + unique_id + "&uuid=" + current_uuid;
                http_requester->request(url, "GET", PackedByteArray(), Dictionary(), _get_ssl_options(),
                    callable_mp(this, &NightfallComputerManager::_on_pair_request_completed).bind(6, pair_generation), 120000);
                return;
            }

            pair_state = PAIR_STAGE_1_GET_CERT;
            NF_LOG("NightfallPair", "Stage 0 done, moving to STAGE_1_GET_CERT");
            _step_pair();
            break;
        }
        case 1: {
            String plaincert = _extract_xml_value(xml, "plaincert");
            if (plaincert.is_empty()) {
                String status_msg = _extract_xml_value(xml, "status_message");
                if (status_msg.is_empty()) {
                    // Sunshine/Apollo put the reason in an attribute:
                    // <root status_code="400" status_message="...">
                    int a = xml.find("status_message=\"");
                    if (a != -1) {
                        a += 16;
                        int b = xml.find("\"", a);
                        if (b > a) status_msg = xml.substr(a, b - a).xml_unescape();
                    }
                }
                NF_LOG("NightfallPair", "getservercert without plaincert: %s", xml.left(300).utf8().get_data());
                pair_state = PAIR_ERROR;
                if (parent_node_) { parent_node_->call("_on_pair_completed", false, status_msg.is_empty() ? "No server certificate received." : status_msg); }
                return;
            }

            server_cert_pem = _hex_to_bytes(plaincert).get_string_from_ascii();
            NF_LOG("NightfallPair", "Stage 1 done, got server cert (len=%d), moving to STAGE_2", server_cert_pem.length());

            pair_state = PAIR_STAGE_2_CLIENT_CHALLENGE;
            _step_pair();
            break;
        }
        case 2: {
            String resp_hex = _extract_xml_value(xml, "challengeresponse");
            if (resp_hex.is_empty()) {
                if (parent_node_) { parent_node_->call("_on_pair_completed", false, "Empty challenge response"); }
                return;
            }

            PackedByteArray resp_enc = _hex_to_bytes(resp_hex);
            PackedByteArray resp_dec = _decrypt_aes_ecb(resp_enc, pair_aes_key);

            if (resp_dec.size() < 48) {
                if (parent_node_) { parent_node_->call("_on_pair_completed", false, "Invalid server response size"); }
                return;
            }

            server_challenge = resp_dec.slice(32, 48);

            NF_LOG("NightfallPair", "Stage 2 done, moving to STAGE_3_SERVER_RESPONSE");
            pair_state = PAIR_STAGE_3_SERVER_RESPONSE;
            _step_pair();
            break;
        }
        case 3: {
            String pairing_secret_hex = _extract_xml_value(xml, "pairingsecret");
            PackedByteArray pairing_secret = _hex_to_bytes(pairing_secret_hex);
            if (pairing_secret.size() >= 16) {
                server_secret = pairing_secret.slice(0, 16);
            }

            pair_state = PAIR_STAGE_4_CLIENT_SECRET;
            NF_LOG("NightfallPair", "Stage 3 done, moving to STAGE_4_CLIENT_SECRET");
            _step_pair();
            break;
        }
        case 4: {
            pair_state = PAIR_STAGE_5_HTTPS_CHALLENGE;
            NF_LOG("NightfallPair", "Stage 4 done, moving to STAGE_5_HTTPS_CHALLENGE (https_port=%d)", (int)pair_https_port);
            _step_pair();
            break;
        }
        case 5: {
            Dictionary host_data;
            host_data["hostname"] = pair_ip;
            host_data["localaddress"] = pair_ip;
            if (_is_link_local(pair_ip)) {
                host_data["usb_address"] = pair_ip;
            }
            host_data["uuid"] = current_uuid;
            host_data["srvcert"] = server_cert_pem;
            host_data["https_port"] = pair_https_port;
            host_data["http_port"] = pair_port;
            host_data["server_unique_id"] = server_unique_id;
            if (!pair_mac.is_empty()) {
                host_data["mac"] = pair_mac;
            }
            // Pairing again over USB Link keeps the network address this
            // server was saved with: the cable address alone stops working
            // when the cable or USB Link is off.
            if (_is_link_local(pair_ip) && !server_unique_id.is_empty()) {
                Array saved = config_manager->get_hosts();
                for (int i = 0; i < saved.size(); i++) {
                    Dictionary h = saved[i];
                    String local = h.get("localaddress", "");
                    if (String(h.get("server_unique_id", "")) == server_unique_id && !local.is_empty() && !_is_link_local(local)) {
                        host_data["localaddress"] = local;
                        host_data["hostname"] = h.get("hostname", local);
                        if (!host_data.has("mac") && !String(h.get("mac", "")).is_empty()) {
                            host_data["mac"] = h["mac"];
                        }
                        break;
                    }
                }
            }
            config_manager->remove_superseded_hosts(pair_ip, pair_https_port, server_unique_id);
            config_manager->add_host(host_data);

            pair_state = PAIR_FINISHED;
            NF_LOG("NightfallPair", "Stage 5 done, PAIRING SUCCESSFUL");
            if (parent_node_) { parent_node_->call("_on_pair_completed", true, "Pairing successful"); }
            break;
        }
    }
}

String NightfallComputerManager::get_last_paired_unique_id() {
    return server_unique_id;
}

void NightfallComputerManager::cancel_pair() {
    if (!config_manager.is_valid()) return;
    if (pair_state >= PAIR_STAGE_1_GET_CERT && pair_state <= PAIR_STAGE_5_HTTPS_CHALLENGE) {
        String uuid = _get_uuid();
        String url = "http://" + _bracket_host(pair_ip) + ":" + String::num_int64(pair_port) + "/unpair?uniqueid=" + unique_id + "&uuid=" + uuid;
        http_requester->request(url, "GET", PackedByteArray(), Dictionary(), Dictionary(), Callable());
    }
    _reset_pairing();
}

void NightfallComputerManager::_schedule_retry(int step) {
    if (pair_state == PAIR_IDLE || pair_state == PAIR_FINISHED || pair_state == PAIR_ERROR)
        return;

    Ref<NightfallComputerManager> self(this);
    const uint64_t generation = pair_generation;
    std::thread([self, generation]() {
        std::this_thread::sleep_for(std::chrono::seconds(1));
        callable_mp(self.ptr(), &NightfallComputerManager::_step_pair_if_current).call_deferred(generation);
    }).detach();
}

void NightfallComputerManager::unpair(int host_id) {
    if (!config_manager.is_valid()) return;
    config_manager->remove_host(host_id);
}

void NightfallComputerManager::_step_pair_if_current(uint64_t generation) {
    if (generation == pair_generation) _step_pair();
}

void NightfallComputerManager::_reset_pairing() {
    ++pair_generation;
    pair_state = PAIR_IDLE;
    is_requesting = false;
    pair_start_time = 0;
    server_unique_id = "";
    server_cert_pem = "";
    server_secret.clear();
    server_challenge.clear();
    client_secret_random.clear();
    client_pairing_secret.clear();
}

void NightfallComputerManager::connect_to_computer(String ip, int port, Callable callback) {
    if (!config_manager.is_valid()) return;
    String url = "http://" + _bracket_host(ip) + ":" + String::num_int64(port) + "/serverinfo?uniqueid=" + _get_unique_id() + "&uuid=" + _get_uuid();
    http_requester->request(url, "GET", PackedByteArray(), Dictionary(), Dictionary(),
            callable_mp(this, &NightfallComputerManager::_on_server_info_completed).bind(Variant(callback), Variant(ip)));
}

void NightfallComputerManager::_on_server_info_completed(int code, PackedByteArray body, Dictionary headers, String error, Callable callback, String ip) {
    Dictionary result;
    result["status"] = (code == 200) ? "online" : "offline";
    if (code == 200) {
        String xml = body.get_string_from_utf8();
        result["hostname"] = _extract_xml_value(xml, "hostname");
        result["uniqueid"] = _extract_xml_value(xml, "uniqueid");
        result["paired"] = _extract_xml_value(xml, "PairStatus") == "1";
        result["ip"] = ip;

        String port_str = _extract_xml_value(xml, "HttpsPort");
        int port = port_str.is_empty() ? 47984 : port_str.to_int();
        result["https_port"] = port;
        cached_https_ports[ip] = port;
    }
    if (callback.is_valid())
        callback.call(result);
}

void NightfallComputerManager::get_app_list(int host_id, Callable callback) {
    if (!config_manager.is_valid()) return;
    Array hosts = config_manager->get_hosts();
    String ip;
    int port = 47984;
    for (int i = 0; i < hosts.size(); i++) {
        Dictionary host = hosts[i];
        if ((int64_t)host["id"] == host_id) {
            ip = _host_address(host);
            port = host.get("https_port", 47984);
        }
    }
    if (ip.is_empty())
        return;

    String url = "https://" + _bracket_host(ip) + ":" + String::num_int64(port) + "/applist?uniqueid=" + unique_id + "&uuid=" + _get_uuid();
    http_requester->request(url, "GET", PackedByteArray(), Dictionary(), _get_ssl_options(),
            callable_mp(this, &NightfallComputerManager::_on_app_list_completed).bind(Variant(host_id), Variant(callback)));
}

void NightfallComputerManager::_on_app_list_completed(int code, PackedByteArray body, Dictionary headers, String error, int host_id, Callable callback) {
    if (code == 200) {
        Array existing_apps = config_manager->get_apps(host_id);
        Array existing_ids;
        for (int i = 0; i < existing_apps.size(); i++) {
            Dictionary app = existing_apps[i];
            existing_ids.append(app.get("id", 0));
        }

        String xml = body.get_string_from_utf8();
        Array fresh_ids;
        int pos = 0;
        while (true) {
            int start = xml.find("<App>", pos);
            if (start == -1) break;
            int end = xml.find("</App>", start);
            if (end == -1) break;

            String app_xml = xml.substr(start, end - start + 6);
            Dictionary app_data;
            app_data["name"] = _extract_xml_value(app_xml, "AppTitle");
            int app_id = _extract_xml_value(app_xml, "ID").to_int();
            app_data["id"] = app_id;
            fresh_ids.append(app_id);

            if (!existing_ids.has(app_id)) {
                config_manager->add_app(host_id, app_data);
                existing_ids.append(app_id);
            }

            pos = end + 6;
        }

        // Drop apps the host no longer lists. Renaming or re-saving an app in
        // Sunshine's web UI gives it a new ID; the old entry used to stay cached
        // and launching it failed with "Failed to start the specified
        // application" (404). An empty/unparsable reply keeps the cache.
        if (!fresh_ids.is_empty()) {
            for (int i = existing_apps.size() - 1; i >= 0; i--) {
                Dictionary app = existing_apps[i];
                if (!fresh_ids.has(app.get("id", 0))) {
                    NF_LOG("NightfallApps", "Removing stale app '%s' (id=%d)",
                            String(app.get("name", "")).utf8().get_data(), (int)app.get("id", 0));
                    config_manager->remove_app(host_id, (int)app.get("index", i + 1));
                }
            }
        }
    }
    if (callback.is_valid())
        callback.call(code == 200);
}

void NightfallComputerManager::get_app_cover(int host_id, int app_id, Callable callback) {
    if (!config_manager.is_valid()) return;
    Array hosts = config_manager->get_hosts();
    String ip;
    int port = 47984;
    for (int i = 0; i < hosts.size(); i++) {
        Dictionary host = hosts[i];
        if ((int64_t)host["id"] == host_id) {
            ip = _host_address(host);
            port = host.get("https_port", 47984);
        }
    }
    if (ip.is_empty()) return;

    String url = "https://" + _bracket_host(ip) + ":" + String::num_int64(port) + "/appasset?uniqueid=" + unique_id + "&uuid=" + _get_uuid() + "&appid=" + String::num_int64(app_id);
    http_requester->request(url, "GET", PackedByteArray(), Dictionary(), _get_ssl_options(),
            callable_mp(this, &NightfallComputerManager::_on_app_cover_completed).bind(Variant(callback)));
}

void NightfallComputerManager::_on_app_cover_completed(int code, PackedByteArray body, Dictionary headers, String error, Callable callback) {
    if (code == 200 && callback.is_valid()) {
        Ref<Image> img;
        img.instantiate();
        if (img->load_png_from_buffer(body) == OK || img->load_jpg_from_buffer(body) == OK) {
            Ref<ImageTexture> tex = ImageTexture::create_from_image(img);
            callback.call(tex);
            return;
        }
    }
    if (callback.is_valid())
        callback.call(Variant());
}

void NightfallComputerManager::establish_stream(int host_id, int app_id, Dictionary options, Callable callback) {
    if (!config_manager.is_valid()) return;
    Array hosts = config_manager->get_hosts();
    String ip;
    int port = 47984;
    for (int i = 0; i < hosts.size(); i++) {
        Dictionary host = hosts[i];
        if ((int64_t)host["id"] == host_id) {
            ip = _host_address(host);
            port = host.get("https_port", 47984);
            break;
        }
    }
    // Nightfall Meteor (meteor/) answered the client's probe, so the launch
    // goes through its port, which forwards to Sunshine's (see meteor_client.gd).
    if (options.has("meteor_https_port")) {
        port = options["meteor_https_port"];
        options.erase("meteor_https_port");
    }

    if (ip.is_empty()) {
        if (callback.is_valid()) {
            Dictionary err;
            err["status"] = "error";
            err["message"] = "Host not found";
            callback.call(err);
        }
        return;
    }

    Dictionary ctx;
    ctx["ip"] = ip;
    ctx["port"] = port;
    ctx["app_id"] = app_id;
    ctx["options"] = options;
    ctx["callback"] = callback;

    PackedByteArray rikey_bytes = _generate_random_bytes(16);
    ctx["rikey"] = _bytes_to_hex(rikey_bytes);
    ctx["rikey_raw"] = rikey_bytes;

    PackedByteArray rikeyid_bytes = _generate_random_bytes(4);
    int64_t rikeyid = rikeyid_bytes.decode_u32(0);
    ctx["rikeyid"] = rikeyid;

    String url = "https://" + _bracket_host(ip) + ":" + String::num_int64(port) + "/serverinfo?uniqueid=" + unique_id + "&uuid=" + _get_uuid();
    http_requester->request(url, "GET", PackedByteArray(), Dictionary(), _get_ssl_options(),
            callable_mp(this, &NightfallComputerManager::_on_launch_serverinfo_completed).bind(ctx));
}

void NightfallComputerManager::_on_launch_serverinfo_completed(int code, PackedByteArray body, Dictionary headers, String error, Dictionary ctx) {
    if (code != 200) {
        Callable cb = ctx["callback"];
        if (cb.is_valid()) {
            Dictionary res;
            res["status"] = "error";
            res["message"] = "Server check failed: " + error;
            cb.call(res);
        }
        return;
    }

    String xml = body.get_string_from_utf8();
    String current_game_str = _extract_xml_value(xml, "currentgame");
    int current_game = current_game_str.to_int();

    String scms_str = _extract_xml_value(xml, "ServerCodecModeSupport");
    if (!scms_str.is_empty()) {
        if (!ctx.has("options"))
            ctx["options"] = Dictionary();
        Dictionary opts = ctx["options"];
        opts["server_codec_mode_support"] = scms_str.to_int();

        String app_version = _extract_xml_value(xml, "appversion");
        String gfe_version = _extract_xml_value(xml, "GfeVersion");
        opts["app_version"] = app_version;
        opts["gfe_version"] = gfe_version;

        ctx["options"] = opts;
    }

    String app_version = _extract_xml_value(xml, "appversion");
    if (!app_version.is_empty()) {
        ctx["app_version"] = app_version;
    }

    String gfe_version = _extract_xml_value(xml, "GfeVersion");
    if (!gfe_version.is_empty()) {
        ctx["gfe_version"] = gfe_version;
    }

    // Apollo-family hosts (Apollo, Vibepollo) report what this client may do;
    // new clients after the first get only view and list. -1: not reported.
    String permission_str = _extract_xml_value(xml, "Permission");
    ctx["host_permission"] = permission_str.is_empty() ? (int64_t)-1 : permission_str.to_int();

    String command = (current_game != 0) ? "resume" : "launch";

    _perform_launch_request(ctx, command);
}

void NightfallComputerManager::_perform_launch_request(Dictionary ctx, String command) {
    String ip = ctx["ip"];
    int port = ctx["port"];
    int app_id = ctx["app_id"];
    Dictionary options = ctx["options"];

    String rikey = ctx["rikey"];
    int64_t rikeyid = ctx["rikeyid"];

    options["rikey"] = rikey;
    options["rikeyid"] = rikeyid;
    options["ip"] = ip;

    String url = "https://" + _bracket_host(ip) + ":" + String::num_int64(port) + "/" + command + "?uniqueid=" + unique_id + "&uuid=" + _get_uuid();
    url += "&appid=" + String::num_int64(app_id);
    url += "&rikey=" + rikey;
    url += "&rikeyid=" + String::num_int64(rikeyid);

    if (options.has("limelight_query_parameters")) {
        String frag = options["limelight_query_parameters"];
        if (!frag.is_empty()) {
            url += frag;
        }
    }

    if (options.has("surroundAudioInfo") && !options.has("surround_audio_info")) {
        options["surround_audio_info"] = options["surroundAudioInfo"];
    }

    if (options.has("width") && options.has("height") && options.has("fps")) {
        String mode = String::num_int64(options["width"]) + "x" + String::num_int64(options["height"]) + "x" + String::num_int64(options["fps"]);
        url += "&mode=" + mode;
    }

    if (options.has("capture_outputs")) {
        String outputs = options["capture_outputs"];
        if (!outputs.is_empty()) {
            url += "&outputs=" + outputs.uri_encode();
        }
    }
    if (options.has("virtual_only") && (int64_t)options["virtual_only"] == 1) url += "&virtual_only=1";
    if (options.has("virtual_displays")) {
        int64_t virtual_displays = options["virtual_displays"];
        if (virtual_displays > 0) url += "&virtual_displays=" + String::num_int64(virtual_displays);
    }
    if (options.has("virtual_modes")) url += "&virtual_modes=" + String(options["virtual_modes"]).uri_encode();
    if (options.has("nf_physical_modes")) url += "&nf_physical_modes=" + String(options["nf_physical_modes"]).uri_encode();
    for (const char *key : {"nf_budget", "nf_max_axis", "nf_max_pixels", "nf_physical_w", "nf_physical_h", "nf_physical_scale", "nf_require_fit"}) {
        if (options.has(key)) url += "&" + String(key) + "=" + String::num_int64(options[key]);
    }
    if (options.has("sops")) url += "&sops=" + String::num_int64(options["sops"]);
    if (options.has("surround_audio_info")) url += "&surroundAudioInfo=" + String::num_int64(options["surround_audio_info"]);
    if (options.has("surround_params")) url += "&surroundParams=" + String(options["surround_params"]);
    if (options.has("remote_controllers_bitmap")) url += "&remoteControllersBitmap=" + String::num_int64(options["remote_controllers_bitmap"]);
    if (options.has("gcmap")) url += "&gcmap=" + String::num_int64(options["gcmap"]);
    if (options.has("additional_states")) url += "&additionalStates=" + String::num_int64(options["additional_states"]);
    if (options.has("corever")) url += "&corever=" + String::num_int64(options["corever"]);
    if (options.has("continuous_audio")) url += "&continuousAudio=" + String::num_int64(options["continuous_audio"]);

    int hdr_mode = options.get("hdr_mode", 0);
    if (options.has("hdr_mode")) url += "&hdrMode=" + String::num_int64(hdr_mode);

    int local_audio = options.get("local_audio_play_mode", 1);
    url += "&localAudioPlayMode=" + String::num_int64(local_audio);

    if (hdr_mode == 1) {
        url += "&clientHdrCapVersion=" + String::num_int64(options.get("client_hdr_cap_version", 0));
        url += "&clientHdrCapSupportedFlagsInUint32=" + String::num_int64(options.get("client_hdr_cap_supported_flags", 0));
        url += "&clientHdrCapMetaDataId=" + String(options.get("client_hdr_cap_meta_data_id", "NV_STATIC_METADATA_TYPE_1"));
        url += "&clientHdrCapDisplayData=" + String(options.get("client_hdr_cap_display_data", "0x0x0x0x0x0x0x0x0x0x0"));
    }

    Array keys = options.keys();
    for (int i = 0; i < keys.size(); i++) {
        String key = keys[i];
        if (key == "width" || key == "height" || key == "fps" ||
                key == "sops" || key == "surround_audio_info" || key == "surround_params" ||
                key == "remote_controllers_bitmap" || key == "gcmap" || key == "additional_states" ||
                key == "corever" || key == "continuous_audio" ||
                key == "hdr_mode" || key == "local_audio_play_mode" ||
                key == "client_hdr_cap_version" || key == "client_hdr_cap_supported_flags" ||
                key == "client_hdr_cap_meta_data_id" || key == "client_hdr_cap_display_data" ||
                key == "limelight_query_parameters") {
            continue;
        }
        url += "&" + key + "=" + String(options[key]);
    }

    http_requester->request(url, "GET", PackedByteArray(), Dictionary(), _get_ssl_options(),
            callable_mp(this, &NightfallComputerManager::_on_launch_request_completed).bind(ctx));
}

void NightfallComputerManager::_on_launch_request_completed(int code, PackedByteArray body, Dictionary headers, String error, Dictionary ctx) {
    Callable cb = ctx["callback"];
    if (!cb.is_valid()) return;

    Dictionary response = ctx.duplicate();
    response.erase("callback");

    if (code == 200) {
        String xml = body.get_string_from_utf8();
        String session_url = _extract_xml_value(xml, "sessionUrl0");

        if (!session_url.is_empty()) {
            response["status"] = "success";
            response["session_url"] = session_url;

            Dictionary opts = ctx.get("options", Dictionary());
            opts["session_url"] = session_url;

            Array keys = opts.keys();
            for (int i = 0; i < keys.size(); i++) {
                response[keys[i]] = opts[keys[i]];
            }

            String ip = ctx["ip"];
            int port = ctx["port"];
            _fetch_display_manifest(response, cb, ip, port);
            return;
        } else {
            // The server may explain exactly why (e.g. status_message="Cannot find
            // requested application" as an XML attribute, not a nested element, for
            // a 404). Surface that verbatim instead of the generic fallback message,
            // so the caller doesn't mistake an unambiguous failure (wrong app id) for
            // a stale-pairing symptom and tear down a perfectly good pairing over it.
            String status_message = _extract_xml_attr(xml, "status_message");
            if (status_message.is_empty()) {
                status_message = _extract_xml_value(xml, "status_message");
            }
            NF_LOG("NightfallLaunch", "code=%d xml_len=%d status_message=[%s] raw_xml=[%s]", code, xml.length(), status_message.utf8().get_data(), xml.utf8().get_data());
            response["status"] = "error";
            response["message"] = status_message.is_empty()
                ? "Session URL not found in response. Game may be stuck."
                : status_message;
            response["xml_debug"] = xml;
        }
    } else {
        // A non-200 launch/resume failure can still carry a real explanation in
        // its body (e.g. the multi-monitor Polaris extension rejecting a non-contiguous
        // `outputs=` selection with a 400 + status_message) rather than the
        // 200-with-embedded-error-XML shape GameStream conventionally uses.
        // Try to surface that verbatim instead of the generic HTTP error, same
        // reasoning as the 200 branch above - don't let a specific, actionable
        // rejection reason get replaced with "Launch/Resume failed (400): ...".
        String body_xml = body.get_string_from_utf8();
        String status_message = _extract_xml_attr(body_xml, "status_message");
        if (status_message.is_empty()) {
            status_message = _extract_xml_value(body_xml, "status_message");
        }
        NF_LOG("NightfallLaunch", "non-200 code=%d error=[%s] status_message=[%s]", code, error.utf8().get_data(), status_message.utf8().get_data());
        response["status"] = "error";
        response["message"] = status_message.is_empty()
            ? ("Launch/Resume failed (" + String::num_int64(code) + "): " + error)
            : status_message;
        response["xml_debug"] = body_xml;
    }

    cb.call(response);
}

// Best-effort: only hosts running Nightfall's multi-monitor Polaris extension (in
// development, not part of stock Polaris) serve this. Missing/failed/malformed
// responses just proceed without a
// manifest - the client falls back to its own single/replicated layout.
void NightfallComputerManager::_fetch_display_manifest(Dictionary response, Callable callback, String ip, int port) {
    String url = "https://" + _bracket_host(ip) + ":" + String::num_int64(port) + "/polaris/v1/display/manifest?uniqueid=" + unique_id + "&uuid=" + _get_uuid();
    http_requester->request(url, "GET", PackedByteArray(), Dictionary(), _get_ssl_options(),
            callable_mp(this, &NightfallComputerManager::_on_display_manifest_completed).bind(Variant(response), Variant(callback), Variant(ip), Variant(port)));
}

void NightfallComputerManager::_on_display_manifest_completed(int code, PackedByteArray body, Dictionary headers, String error, Dictionary response, Callable callback, String ip, int port) {
    if (code == 200) {
        Ref<JSON> json;
        json.instantiate();
        if (json->parse(body.get_string_from_utf8()) == OK) {
            Variant data = json->get_data();
            if (data.get_type() == Variant::DICTIONARY) {
                response["manifest"] = data;
            }
        }
    }
    // NOTE: this used to chain straight into _fetch_session_status() here, firing a
    // GET /polaris/v1/session/status immediately after every launch response. Pulled
    // out because it lines up exactly with a newly-reproducible Polaris hang: the
    // session-launch path holds sync.mutex (a recursive_mutex) through async
    // post-launch setup, and get_session_status_view() (behind /session/status) takes
    // the same lock - hitting it while that setup is still in flight is a plausible
    // deadlock/thread-starvation source that did not exist before this call was added.
    // cursor_supported/cursor_visible just stay absent from the response now (Host
    // Cursor toggle degrades to "unsupported", same as any non-Polaris host) until
    // this is refetched lazily from somewhere that isn't racing session setup.
    callback.call(response);
}

// Best-effort, same reasoning as _fetch_display_manifest: only Polaris hosts expose
// this endpoint. Its "cursor_visible" field doubles as the capability probe for the
// client's cursor toggle - a missing/malformed response just means the toggle stays
// unavailable, matching how Sunshine/Apollo hosts (no such endpoint) behave today.
void NightfallComputerManager::_fetch_session_status(Dictionary response, Callable callback, String ip, int port) {
    String url = "https://" + _bracket_host(ip) + ":" + String::num_int64(port) + "/polaris/v1/session/status?uniqueid=" + unique_id + "&uuid=" + _get_uuid();
    http_requester->request(url, "GET", PackedByteArray(), Dictionary(), _get_ssl_options(),
            callable_mp(this, &NightfallComputerManager::_on_session_status_completed).bind(Variant(response), Variant(callback)));
}

void NightfallComputerManager::_on_session_status_completed(int code, PackedByteArray body, Dictionary headers, String error, Dictionary response, Callable callback) {
    if (code == 200) {
        Ref<JSON> json;
        json.instantiate();
        if (json->parse(body.get_string_from_utf8()) == OK) {
            Variant data = json->get_data();
            if (data.get_type() == Variant::DICTIONARY) {
                Dictionary status = data;
                if (status.has("cursor_visible")) {
                    response["cursor_supported"] = true;
                    response["cursor_visible"] = (bool)status["cursor_visible"];
                }
            }
        }
    }
    callback.call(response);
}

void NightfallComputerManager::stop_stream(int host_id, Callable callback) {
    if (!config_manager.is_valid()) return;
    Array hosts = config_manager->get_hosts();
    String ip;
    int port = 47984;
    for (int i = 0; i < hosts.size(); i++) {
        Dictionary host = hosts[i];
        if ((int64_t)host["id"] == host_id) {
            ip = _host_address(host);
            port = host.get("https_port", 47984);
        }
    }

    if (ip.is_empty()) {
        NF_LOG("NightfallPair", "stop_stream: host_id %d not found", host_id);
        return;
    }

    String url = "https://" + _bracket_host(ip) + ":" + String::num_int64(port) + "/cancel?uniqueid=" + unique_id + "&uuid=" + _get_uuid();
    http_requester->request(url, "GET", PackedByteArray(), Dictionary(), _get_ssl_options(),
            callable_mp(this, &NightfallComputerManager::_on_simple_request_completed).bind(Variant(callback)));
}

void NightfallComputerManager::_on_simple_request_completed(int code, PackedByteArray body, Dictionary headers, String error, Callable callback) {
    if (callback.is_valid())
        callback.call(code == 200 ? body.get_string_from_utf8() : "");
}

// Ends the host's session at an explicit address, e.g. the port Meteor's proxy
// listens on (the one launch/resume use), and reports the reply body ("" on failure).
void NightfallComputerManager::stop_stream_at(String ip, int port, Callable callback) {
    if (ip.is_empty()) {
        if (callback.is_valid()) callback.call(String());
        return;
    }
    String url = "https://" + _bracket_host(ip) + ":" + String::num_int64(port) + "/cancel?uniqueid=" + unique_id + "&uuid=" + _get_uuid();
    NF_LOG("NightfallPair", "stop_stream_at: sending /cancel to %s:%d", ip.utf8().get_data(), port);
    http_requester->request(url, "GET", PackedByteArray(), Dictionary(), _get_ssl_options(),
            callable_mp(this, &NightfallComputerManager::_on_simple_request_completed).bind(Variant(callback)));
}

void NightfallComputerManager::cancel_host_stream(int host_id, String ip, int port) {
    if (ip.is_empty()) return;
    String url = "https://" + _bracket_host(ip) + ":" + String::num_int64(port) + "/cancel?uniqueid=" + unique_id + "&uuid=" + _get_uuid();
    http_requester->request(url, "GET", PackedByteArray(), Dictionary(), _get_ssl_options(), Callable());
    NF_LOG("NightfallPair", "cancel_host_stream: sent /cancel to %s:%d", ip.utf8().get_data(), port);
}

// Pre-launch, best-effort probe: lets the caller learn the real desktop composite size
// (e.g. a wide multi-monitor frame) BEFORE requesting a stream resolution, instead of
// discovering it only after already launching at a guessed/legacy default. Same endpoint
// _fetch_display_manifest() polls post-launch; only Polaris X11 hosts running the
// multi-monitor extension (in development, not stock Polaris) populate it - a
// missing/malformed response just means the caller keeps its own fallback resolution.
// query (optional, already URL-encoded) carries launch options such as
// "outputs=...&virtual_displays=2": Meteor's host then answers with the screen
// plan a launch with those options would get, so the launch can ask for exactly
// that frame size.
void NightfallComputerManager::fetch_display_manifest(int host_id, Callable callback, String query) {
    if (!config_manager.is_valid()) {
        callback.call(Dictionary());
        return;
    }
    Array hosts = config_manager->get_hosts();
    String ip;
    int port = 47984;
    for (int i = 0; i < hosts.size(); i++) {
        Dictionary host = hosts[i];
        if ((int64_t)host["id"] == host_id) {
            ip = _host_address(host);
            port = host.get("https_port", 47984);
        }
    }

    if (ip.is_empty()) {
        NF_LOG("NightfallPair", "fetch_display_manifest: host_id %d not found", host_id);
        callback.call(Dictionary());
        return;
    }

    String url = "https://" + _bracket_host(ip) + ":" + String::num_int64(port) + "/polaris/v1/display/manifest?uniqueid=" + unique_id + "&uuid=" + _get_uuid();
    if (!query.is_empty()) {
        url += "&" + query;
    }
    NF_LOG("NightfallPrelaunch", "dispatching GET %s", url.utf8().get_data());
    http_requester->request(url, "GET", PackedByteArray(), Dictionary(), _get_ssl_options(),
            callable_mp(this, &NightfallComputerManager::_on_prelaunch_manifest_completed).bind(Variant(callback)));
}

void NightfallComputerManager::_on_prelaunch_manifest_completed(int code, PackedByteArray body, Dictionary headers, String error, Callable callback) {
    NF_LOG("NightfallPrelaunch", "completed code=%d body_len=%d error=[%s]", code, body.size(), error.utf8().get_data());
    if (code == 200) {
        Ref<JSON> json;
        json.instantiate();
        if (json->parse(body.get_string_from_utf8()) == OK) {
            Variant data = json->get_data();
            if (data.get_type() == Variant::DICTIONARY) {
                callback.call(data);
                return;
            }
        }
    }
    callback.call(Dictionary());
}

void NightfallComputerManager::request_clipboard(int host_id, bool write, String text, Callable callback) {
    String ip;
    int port = 47984;
    if (config_manager.is_valid()) {
        Array hosts = config_manager->get_hosts();
        for (int i = 0; i < hosts.size(); i++) {
            Dictionary host = hosts[i];
            if ((int64_t)host["id"] == host_id) { ip = _host_address(host); port = host.get("https_port", 47984); break; }
        }
    }
    if (ip.is_empty() || !http_requester || text.to_utf8_buffer().size() > 65536) {
        Dictionary result; result["ok"] = false; result["status"] = 0;
        if (callback.is_valid()) callback.call(result);
        return;
    }
    Dictionary headers; headers["Content-Type"] = "text/plain; charset=utf-8";
    String url = "https://" + _bracket_host(ip) + ":" + String::num_int64(port) + "/actions/clipboard?uniqueid=" + unique_id + "&uuid=" + _get_uuid() + "&type=text";
    http_requester->request(url, write ? "POST" : "GET", write ? text.to_utf8_buffer() : PackedByteArray(), headers, _get_ssl_options(),
        callable_mp(this, &NightfallComputerManager::_on_clipboard_completed).bind(Variant(callback)), 3000);
}

void NightfallComputerManager::_on_clipboard_completed(int code, PackedByteArray body, Dictionary headers, String error, Callable callback) {
    if (!callback.is_valid()) return;
    Dictionary result;
    result["ok"] = code == 200 && body.size() <= 65536;
    result["status"] = code;
    if (code == 200 && body.size() <= 65536) result["text"] = body.get_string_from_utf8();
    callback.call(result);
}

void NightfallComputerManager::set_cursor_visible(int host_id, bool visible, Callable callback) {
    if (!config_manager.is_valid()) return;
    Array hosts = config_manager->get_hosts();
    String ip;
    int port = 47984;
    for (int i = 0; i < hosts.size(); i++) {
        Dictionary host = hosts[i];
        if ((int64_t)host["id"] == host_id) {
            ip = _host_address(host);
            port = host.get("https_port", 47984);
        }
    }

    if (ip.is_empty()) {
        NF_LOG("NightfallPair", "set_cursor_visible: host_id %d not found", host_id);
        return;
    }

    Dictionary body_dict;
    body_dict["visible"] = visible;
    Ref<JSON> json;
    json.instantiate();
    String body_str = json->stringify(body_dict);

    Dictionary headers;
    headers["Content-Type"] = "application/json";

    String url = "https://" + _bracket_host(ip) + ":" + String::num_int64(port) + "/polaris/v1/session/cursor?uniqueid=" + unique_id + "&uuid=" + _get_uuid();
    http_requester->request(url, "POST", body_str.to_utf8_buffer(), headers, _get_ssl_options(),
            callable_mp(this, &NightfallComputerManager::_on_set_cursor_visible_completed).bind(Variant(callback)));
}

void NightfallComputerManager::_on_set_cursor_visible_completed(int code, PackedByteArray body, Dictionary headers, String error, Callable callback) {
    if (!callback.is_valid()) return;
    Dictionary response;
    if (code == 200) {
        Ref<JSON> json;
        json.instantiate();
        if (json->parse(body.get_string_from_utf8()) == OK) {
            Variant data = json->get_data();
            if (data.get_type() == Variant::DICTIONARY) {
                Dictionary status = data;
                response["status"] = "success";
                response["visible"] = status.get("visible", false);
                callback.call(response);
                return;
            }
        }
    }
    response["status"] = "error";
    callback.call(response);
}

PackedByteArray NightfallComputerManager::_generate_random_bytes(int size) {
    Ref<Crypto> c;
    c.instantiate();
    return c->generate_random_bytes(size);
}

PackedByteArray NightfallComputerManager::_calculate_aes_key(const PackedByteArray &salt, const String &pin) {
    PackedByteArray combined = salt;
    combined.append_array(pin.to_ascii_buffer());
    return _sha256(combined).slice(0, 16);
}

PackedByteArray NightfallComputerManager::_encrypt_aes_ecb(const PackedByteArray &data, const PackedByteArray &key) {
    Ref<AESContext> ctx;
    ctx.instantiate();
    ctx->start(AESContext::MODE_ECB_ENCRYPT, key);
    PackedByteArray out = ctx->update(data);
    ctx->finish();
    return out;
}

PackedByteArray NightfallComputerManager::_decrypt_aes_ecb(const PackedByteArray &data, const PackedByteArray &key) {
    Ref<AESContext> ctx;
    ctx.instantiate();
    ctx->start(AESContext::MODE_ECB_DECRYPT, key);
    PackedByteArray out = ctx->update(data);
    ctx->finish();
    return out;
}

PackedByteArray NightfallComputerManager::_sha256(const PackedByteArray &data) {
    Ref<HashingContext> ctx;
    ctx.instantiate();
    ctx->start(HashingContext::HASH_SHA256);
    ctx->update(data);
    return ctx->finish();
}

PackedByteArray NightfallComputerManager::_sign_data(const PackedByteArray &data) {
    Dictionary keys = config_manager->get_client_keys();
    Ref<Crypto> c;
    c.instantiate();
    Ref<CryptoKey> key;
    key.instantiate();
    if (key->load_from_string(keys["key"]) != OK)
        return PackedByteArray();

    PackedByteArray hash = _sha256(data);
    return c->sign(HashingContext::HASH_SHA256, hash, key);
}

PackedByteArray NightfallComputerManager::_extract_signature_from_der(const PackedByteArray &der) {
    int len = der.size();
    const uint8_t *data = der.ptr();
    int pos = 0;

    if (pos >= len || data[pos++] != 0x30)
        return PackedByteArray();

    if (pos >= len) return PackedByteArray();
    if (data[pos] & 0x80) {
        int len_bytes = data[pos] & 0x7F;
        pos += 1 + len_bytes;
    } else {
        pos++;
    }

    int child_count = 0;
    while (pos < len) {
        uint8_t tag = data[pos];

        if (child_count == 2) {
            if (tag == 0x03) {
                pos++;
                int val_len = 0;
                if (data[pos] & 0x80) {
                    int len_bytes = data[pos] & 0x7F;
                    pos++;
                    for (int i = 0; i < len_bytes; i++) {
                        val_len = (val_len << 8) | data[pos++];
                    }
                } else {
                    val_len = data[pos++];
                }

                if (val_len > 1) {
                    return der.slice(pos + 1, pos + val_len);
                }
                return PackedByteArray();
            }
            return PackedByteArray();
        }

        pos++;
        int val_len = 0;
        if (pos < len) {
            if (data[pos] & 0x80) {
                int len_bytes = data[pos] & 0x7F;
                pos++;
                for (int i = 0; i < len_bytes; i++) {
                    if (pos >= len) return PackedByteArray();
                    val_len = (val_len << 8) | data[pos++];
                }
            } else {
                val_len = data[pos++];
            }
        }
        pos += val_len;
        child_count++;
    }

    return PackedByteArray();
}

String NightfallComputerManager::_bytes_to_hex(const PackedByteArray &bytes) {
    return bytes.hex_encode().to_lower();
}

PackedByteArray NightfallComputerManager::_hex_to_bytes(const String &hex) {
    return hex.hex_decode();
}

String NightfallComputerManager::_extract_xml_value(const String &xml, const String &tag) {
	String start_tag = "<" + tag + ">";
	String end_tag = "</" + tag + ">";
	int start = xml.find(start_tag);
	if (start == -1) {
		String xml_lower = xml.to_lower();
		String tag_lower = tag.to_lower();
		String start_lower = "<" + tag_lower + ">";
		String end_lower = "</" + tag_lower + ">";
		start = xml_lower.find(start_lower);
		if (start == -1) return "";
		int end = xml_lower.find(end_lower, start + start_lower.length());
		if (end == -1) return "";
		return xml.substr(start + start_lower.length(), end - (start + start_lower.length()));
	}
	start += start_tag.length();
	int end = xml.find(end_tag, start);
	if (end == -1) return "";
	return xml.substr(start, end - start);
}

// Some responses (e.g. Polaris's boost::property_tree <xmlattr> serialization)
// put status_message on the root element as an attribute rather than a nested
// tag, which _extract_xml_value() can't see.
String NightfallComputerManager::_extract_xml_attr(const String &xml, const String &attr) {
	String needle = attr + String("=\"");
	int start = xml.find(needle);
	if (start == -1) return "";
	start += needle.length();
	int end = xml.find("\"", start);
	if (end == -1) return "";
	return xml.substr(start, end - start);
}

bool NightfallComputerManager::_is_link_local(const String &addr) {
    return addr.to_lower().begins_with("fe80:");
}

String NightfallComputerManager::_host_address(const Dictionary &host) {
    String local = host.get("localaddress", "");
    String usb = host.get("usb_address", "");
    // Records saved before usb_address existed may hold the USB address in
    // localaddress (pairing over USB used to overwrite it).
    if (usb.is_empty() && _is_link_local(local)) {
        usb = local;
        local = "";
    }
    if (!usb.is_empty() && (local.is_empty() || !UsbLinkBridge::current_interface_name().is_empty())) {
        return usb;
    }
    return local;
}

String NightfallComputerManager::get_host_address(const Dictionary &host) {
    return _host_address(host);
}

String NightfallComputerManager::_bracket_host(const String &addr) {
    if (addr.find(":") != -1 && !addr.begins_with("[")) {
        // RFC 6874: a zone inside a URL literal is written as %25<zone>.
        return "[" + UsbLinkBridge::zone_link_local(addr).replace("%", "%25") + "]";
    }
    return addr;
}

String NightfallComputerManager::_get_unique_id() {
    if (!config_manager.is_valid()) {
        return _bytes_to_hex(_generate_random_bytes(8)).to_upper();
    }
    Ref<ConfigFile> cfg = config_manager->get_config();
    if (cfg.is_valid() && cfg->has_section_key("General", "uniqueid")) {
        String existing = cfg->get_value("General", "uniqueid", "");
        if (!existing.is_empty()) return existing;
    }
    String uid = _bytes_to_hex(_generate_random_bytes(8)).to_upper();
    config_manager->set_custom_data(NightfallConfigManager::TARGET_GLOBAL, 0, 0, "uniqueid", uid);
    return uid;
}

String NightfallComputerManager::_get_uuid() {
	if (!config_manager.is_valid()) {
		return _bytes_to_hex(_generate_random_bytes(16)).to_upper();
	}
	Ref<ConfigFile> cfg = config_manager->get_config();
	if (cfg.is_valid() && cfg->has_section_key("General", "uuid")) {
		String existing = cfg->get_value("General", "uuid", "");
		if (!existing.is_empty()) return existing;
	}
	String uid = _bytes_to_hex(_generate_random_bytes(16)).to_upper();
	config_manager->set_custom_data(NightfallConfigManager::TARGET_GLOBAL, 0, 0, "uuid", uid);
	return uid;
}

Dictionary NightfallComputerManager::_get_ssl_options() {
    Dictionary keys = config_manager->get_client_keys();
    Dictionary opts;

    opts["client_cert"] = keys["certificate"];
    opts["client_key"] = keys["key"];
    opts["verify_peer"] = false;

    NF_LOG("NightfallPair", "_get_ssl_options: cert_len=%d key_len=%d", String(keys["certificate"]).length(), String(keys["key"]).length());
    return opts;
}

void NightfallComputerManager::_bind_methods() {
    ClassDB::bind_method(D_METHOD("set_config_manager", "cm"), &NightfallComputerManager::set_config_manager);
    ClassDB::bind_method(D_METHOD("set_http_requester", "req"), &NightfallComputerManager::set_http_requester);

    ClassDB::bind_method(D_METHOD("get_host_address", "host"), &NightfallComputerManager::get_host_address);
    ClassDB::bind_method(D_METHOD("start_pair", "ip", "port"), &NightfallComputerManager::start_pair, DEFVAL(47989));
    ClassDB::bind_method(D_METHOD("cancel_pair"), &NightfallComputerManager::cancel_pair);
    ClassDB::bind_method(D_METHOD("get_last_paired_unique_id"), &NightfallComputerManager::get_last_paired_unique_id);
    ClassDB::bind_method(D_METHOD("unpair", "host_id"), &NightfallComputerManager::unpair);

    ClassDB::bind_method(D_METHOD("connect_to_computer", "ip", "port", "callback"), &NightfallComputerManager::connect_to_computer, DEFVAL(47989), DEFVAL(Callable()));
    ClassDB::bind_method(D_METHOD("get_app_list", "host_id", "callback"), &NightfallComputerManager::get_app_list, DEFVAL(Callable()));
    ClassDB::bind_method(D_METHOD("get_app_cover", "host_id", "app_id", "callback"), &NightfallComputerManager::get_app_cover);
    ClassDB::bind_method(D_METHOD("establish_stream", "host_id", "app_id", "options", "callback"), &NightfallComputerManager::establish_stream);
    ClassDB::bind_method(D_METHOD("stop_stream", "host_id", "callback"), &NightfallComputerManager::stop_stream);
    ClassDB::bind_method(D_METHOD("stop_stream_at", "ip", "port", "callback"), &NightfallComputerManager::stop_stream_at);
    ClassDB::bind_method(D_METHOD("cancel_host_stream", "host_id", "ip", "port"), &NightfallComputerManager::cancel_host_stream, DEFVAL(47984));
    ClassDB::bind_method(D_METHOD("set_cursor_visible", "host_id", "visible", "callback"), &NightfallComputerManager::set_cursor_visible);
    ClassDB::bind_method(D_METHOD("request_clipboard", "host_id", "write", "text", "callback"), &NightfallComputerManager::request_clipboard);
    ClassDB::bind_method(D_METHOD("fetch_display_manifest", "host_id", "callback", "query"), &NightfallComputerManager::fetch_display_manifest, DEFVAL(String()));
}
