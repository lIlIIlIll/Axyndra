package agent_product

import agent_plugin_registry.*

import agent_domain.*
import agent_sdk.*
import agent_extension_runtime.*
import std.collection.*
import std.fs.*
import std.io.*
import std.sync.*
import std.time.*
import oros.json.*
import json_support.*

// Distribution is an explicit host installation choice. It supplies package
// defaults, never capabilities, credentials, an approval or a second registry.
public func applyProductDistributionDefaults(product: ProductRuntime, directory: String): Result<Unit> {
    // These payments cover private collection cells, not the records or text
    // published by the Registry. Nothing receiving a record receives this list.
    let cellPayments = ArrayList<LogicalJsonOwnerReservation>()
    try { applyDistributionDefaultsFrame(product, directory, cellPayments) }
    finally { for (payment in cellPayments) { payment.close() } }
}

private func distributionManifest(root: String): Result<AgentValue> {
    let manifest = parseUnifiedJson(distributionText(root, "distribution.json"), maxBytes: 65536, maxDepth: 16)
    if (manifest.unifiedKind != ValueKind.Object || httpIntentText(manifest, "schema") != "axyndra.distribution/v1" ||
        httpIntentText(manifest, "id") == "" || httpIntentText(manifest, "id").size > 64) {
        return distributionError("distribution.manifest_invalid") }
    for (name in ["schema", "id", "plugins", "context"] where manifest.field(name).isNone()) {
        return distributionError("distribution.manifest_invalid") }
    for (field in manifest.fields where !["schema", "id", "plugins", "context", "policies", "read_scopes", "workspace"].contains(field.name)) {
        return distributionError("distribution.manifest_invalid") }
    let entries = manifest.field("plugins").getOrThrow()
    if (entries.unifiedKind != ValueKind.List || entries.items.size > 32) {
        return distributionError("distribution.manifest_invalid") }
    for (entry in entries.items) {
        if (!httpIntentExactFields(entry, ["path", "namespace", "version", "package_digest", "enabled"]) ||
            entry.field("enabled").getOrThrow().unifiedKind != ValueKind.Boolean) {
            return distributionError("distribution.manifest_invalid") }
    }
    Result.Ok(manifest)
}

// Inventory is the installed Registry, not a projection of bundled descriptors.
// The manifest tells us only whether anything still needs to be installed or
// seeded. Never return an entry from it or use this observation for execution.
func distributionInventoryPresent(product: ProductRuntime, directory: String): Result<Bool> {
    try {
        let root = canonicalize(Path(directory)).toString()
        if (FileInfo(Path(directory)).isSymbolicLink() || !FileInfo(Path(root)).isDirectory()) {
            return distributionError("distribution.root_invalid") }
        let manifest = match (distributionManifest(root)) {
            case Result.Ok(value) => value; case Result.Err(error) => return Result.Err(error) }
        for (entry in manifest.field("plugins").getOrThrow().items) {
            if (!product.hasDistributionDecision(httpIntentText(entry, "namespace"))) { return Result.Ok(false) }
        }
        let settings = Path(product.settingsRoot).join("plugins")
        let policies = manifest.field("policies") ?? objectValue([])
        Result.Ok((manifest.field("workspace").isNone() || exists(settings.join("workspace-tools.json"))) &&
            (manifest.field("read_scopes").isNone() || exists(settings.join("read-scopes.json"))) &&
            (policies.fields.isEmpty() || exists(settings.join("policies.json"))) &&
            (manifest.field("context").getOrThrow().unifiedKind == ValueKind.Null ||
                hasInitialContextConfiguration(product.settingsRoot)))
    } catch (_: Exception) { distributionError("distribution.invalid") }
}

// Only current-byte inspections overlap. Each has its own paid Registry
// scratch; join the entire window before returning or publishing any record.
private func inspectDistributionPackages(product: ProductRuntime, root: String, entries: UnifiedJsonItems,
    descriptors: ArrayList<OwnedPluginPackageDescriptor>, cellPayments: ArrayList<LogicalJsonOwnerReservation>,
    names: HashSet<String>): Result<Unit> {
    var first: Int64 = 0
    while (first < entries.size) {
        let count = min(3, entries.size - first)
        let pending = Array<?Future<PluginRegistryResult<OwnedPluginPackageDescriptor>>>(count, repeat: None)
        var failure: ?String = None
        try {
            for (i in 0..count) {
                let path = distributionMember(root, httpIntentText(entries[first + i], "path"), true)
                pending[i] = Some(spawn { => product.inspectPlugin(path) })
            }
        } catch (_: Exception) {
            // Join earlier inspections first, preserving manifest error order.
        }
        for (i in 0..count) {
            let future = match (pending[i]) {
                case Some(value) => value
                case None => return distributionError(failure ?? "distribution.invalid")
            }
            try {
                match (future.get()) {
                    case PluginRegistryResult.Err(error) =>
                        error.close()
                        if (failure.isNone()) { failure = Some("distribution.package_invalid") }
                    case PluginRegistryResult.Ok(descriptor) =>
                        var retained = false
                        try {
                            if (failure.isSome()) { continue }
                            let entry = entries[first + i]
                            let namespace = httpIntentText(entry, "namespace")
                            if (names.contains(namespace) || !descriptor.textEquals(PluginDescriptorText.Namespace, namespace) ||
                                !descriptor.textEquals(PluginDescriptorText.Version, httpIntentText(entry, "version")) ||
                                !descriptor.textEquals(PluginDescriptorText.ContentDigest, httpIntentText(entry, "package_digest"))) {
                                failure = Some("distribution.package_changed")
                                continue
                            }
                            let payment = productRegistryCellPayment83(descriptor, entries.size * 4)
                            try { cellPayments.add(payment) }
                            catch (error: Exception) { payment.close(); throw error }
                            descriptors.add(descriptor)
                            retained = true
                            names.add(namespace)
                        } finally { if (!retained) { descriptor.close() } }
                }
            } catch (_: LogicalJsonPayloadError) { if (failure.isNone()) { failure = Some("extension.payload_capacity") } }
            catch (_: Exception) { if (failure.isNone()) { failure = Some("distribution.invalid") } }
            finally { pending[i] = None }
        }
        match (failure) { case Some(code) => return distributionError(code); case None => () }
        first += count
    }
    Result.Ok(())
}

private func applyDistributionDefaultsFrame(product: ProductRuntime, directory: String,
    cellPayments: ArrayList<LogicalJsonOwnerReservation>): Result<Unit> {
    let descriptors = ArrayList<OwnedPluginPackageDescriptor>()
    try {
        let root = canonicalize(Path(directory)).toString()
        if (FileInfo(Path(directory)).isSymbolicLink() || !FileInfo(Path(root)).isDirectory()) {
            return distributionError("distribution.root_invalid") }
        let manifest = match (distributionManifest(root)) {
            case Result.Ok(value) => value; case Result.Err(error) => return Result.Err(error) }
        let readScopes = manifest.field("read_scopes")
        match (readScopes) { case Some(value) => if (!distributionReadScopesValid(value)) {
            return distributionError("distribution.read_scopes_invalid") }; case None => () }
        let entries = manifest.field("plugins").getOrThrow()
        let names = HashSet<String>()
        match (inspectDistributionPackages(product, root, entries.items, descriptors, cellPayments, names)) {
            case Result.Err(error) => return Result.Err(error)
            case Result.Ok(_) => ()
        }
        let workspaceDefault = manifest.field("workspace")
        match(workspaceDefault){
            case Some(value)=>
                if(!httpIntentExactFields(value,["namespace","package_digest"])){
                    return distributionError("distribution.workspace_invalid")}
                var matched=false
                for(index in 0..descriptors.size){
                    let descriptor=descriptors[index]
                    if (descriptor.textEquals(PluginDescriptorText.Namespace, httpIntentText(value, "namespace")) &&
                        descriptor.textEquals(PluginDescriptorText.ContentDigest, httpIntentText(value, "package_digest")) &&
                        descriptor.entryKind == PluginEntryKind.NativeExecutable && descriptor.capabilityCount == 1 &&
                        descriptor.capabilityEquals(0, "process.readview") && entries.items[index].field("enabled").getOrThrow().asBool()) {
                        matched = descriptor.contributionCount == 5
                        for (name in ["read", "grep", "glob", "edit", "write"]) {
                            if (!descriptor.hasContribution(PluginContributionKind.Tool, name)) { matched = false; break }
                        }
                    }
                }
                if(!matched){return distributionError("distribution.workspace_invalid")}
            case None=>()
        }
        let policies = manifest.field("policies") ?? objectValue([])
        if (policies.unifiedKind != ValueKind.Object || policies.fields.size > 32) { return distributionError("distribution.policy_invalid") }
        for (policy in policies.fields) {
            let workflowPlan=policy.name=="workflow" && policy.value.field("plan_tool").isSome()
            if(workflowPlan && (policy.value.field("plan_tool").getOrThrow().unifiedKind!=ValueKind.Text ||
                !productDocumentLogicalName(httpIntentText(policy.value,"plan_tool")))){
                return distributionError("distribution.policy_invalid")}
            if (policy.name == "" || policy.name.size > 64 || policy.name.contains("\u{0000}") ||
                !(if(workflowPlan){httpIntentExactFields(policy.value,["namespace","provider","plan_tool"])}
                    else{httpIntentExactFields(policy.value,["namespace","provider"])})) { return distributionError("distribution.policy_invalid") }
            let namespace = httpIntentText(policy.value, "namespace"); let name = httpIntentText(policy.value, "provider")
            if (!names.contains(namespace) || name == "" || name.size > 128 || name.contains("\u{0000}")) {
                return distributionError("distribution.policy_invalid") }
            var present = false
            for (descriptor in descriptors where descriptor.textEquals(PluginDescriptorText.Namespace, namespace)) {
                present = descriptor.hasContribution(PluginContributionKind.Provider, name)
            }
            if (!present) { return distributionError("distribution.policy_invalid") }
            if(workflowPlan){
                var planPresent=false
                for (descriptor in descriptors where descriptor.textEquals(PluginDescriptorText.Namespace, namespace)) {
                    planPresent = descriptor.hasToolExecutionProfile205(httpIntentText(policy.value, "plan_tool"), PluginToolExecutionProfile.DataOnly)
                }
                if(!planPresent){return distributionError("distribution.policy_invalid")}
            }
        }
        let context = manifest.field("context").getOrThrow()
        var template: ?AgentValue = None
        var selectedNamespace = ""
        if (context.unifiedKind != ValueKind.Null) {
            if (!httpIntentExactFields(context, ["namespace", "recipe", "sha256"])) {
                return distributionError("distribution.context_invalid") }
            selectedNamespace = httpIntentText(context, "namespace")
            if (!names.contains(selectedNamespace)) { return distributionError("distribution.context_invalid") }
            let text = distributionText(root, httpIntentText(context, "recipe"))
            if (modelPolicySha256Text(text) != httpIntentText(context, "sha256")) {
                return distributionError("distribution.recipe_changed") }
            let recipe = parseUnifiedJson(text, maxBytes: 65536, maxDepth: 32)
            if (!httpIntentExactFields(recipe, ["schema", "id", "provider", "context"]) ||
                httpIntentText(recipe, "schema") != "axyndra.context-profile/v1" ||
                httpIntentText(recipe, "id") != httpIntentText(manifest, "id")) {
                return distributionError("distribution.context_invalid") }
            let provider = recipe.field("provider").getOrThrow(); let value = recipe.field("context").getOrThrow()
            if (!httpIntentExactFields(provider, ["package", "contribution", "enabled_by_distribution"]) ||
                !readViewRelativePath(httpIntentText(provider, "package")) ||
                provider.field("enabled_by_distribution").getOrThrow().unifiedKind != ValueKind.Boolean ||
                !provider.field("enabled_by_distribution").getOrThrow().asBool() ||
                value.unifiedKind != ValueKind.Object || httpIntentText(value, "namespace") != "$" + "{provider_namespace}" ||
                httpIntentText(value, "package_digest") != "$" + "{provider_package_digest}" ||
                httpIntentText(value, "provider") != httpIntentText(provider, "contribution") ||
                value.field("version").isNone() || value.field("version").getOrThrow().unifiedKind != ValueKind.Number ||
                value.field("version").getOrThrow().asNumberText() != "4") {
                return distributionError("distribution.context_invalid") }
            // Each unique manifest entry already matched its freshly inspected
            // package. Binding this private recipe creates no Registry export.
            for (entry in entries.items where httpIntentText(entry, "namespace") == selectedNamespace) {
                value.put("namespace", textValue(selectedNamespace))
                value.put("package_digest", textValue(httpIntentText(entry, "package_digest")))
                break
            }
            match (product.validateDistributionContext(stringifyUnifiedJson(value))) {
                case Result.Err(error) => return Result.Err(error); case Result.Ok(_) => () }
            template = Some(value)
        }
        // A first install must not enable defaults one at a time: each enable
        // re-mounts every previously enabled plugin and repeats its handshake,
        // so N defaults cost O(N^2) resident generations. Register every
        // default first, then mount each one once through the same activation
        // path. Existing operator records retain their state and activation.
        let registryEmpty = !product.hasInstalledPlugin()
        let enabledNamespaces = ArrayList<String>()
        let firstAssembly = ArrayList<DistributionPluginInstall>()
        for (index in 0..descriptors.size) {
            let descriptor = descriptors[index]; let entry = entries.items[index]
            // Recheck after each preceding import; this is not an activation decision.
            if (product.hasDistributionDecision(httpIntentText(entry, "namespace"))) {
                // Never update, re-enable or shadow an operator's record.
                // Startup and explicit management own its activation.
                continue
            }
            if (registryEmpty) {
                firstAssembly.add(DistributionPluginInstall(
                    productRegistryCopyText83(descriptor.copyText(PluginDescriptorText.Root)),
                    descriptor, entry.field("enabled").getOrThrow().asBool()))
            } else {
                let installed = match (distributionRetryRegistryBusy<ProductPluginRecord>({ =>
                    product.importDistributionDefault(
                        productRegistryCopyText83(descriptor.copyText(PluginDescriptorText.Root)),
                        httpIntentText(entry, "namespace")
                    )
                })) {
                    case PluginRegistryResult.Ok(value) => value
                    case PluginRegistryResult.Err(error) => try { return distributionError(error.code) } finally { error.close() } }
                try {
                    let namespace = httpIntentText(entry, "namespace")
                    if (!installed.descriptor.textEquals(PluginDescriptorText.Namespace, namespace) ||
                        !installed.descriptor.textEquals(PluginDescriptorText.ContentDigest, httpIntentText(entry, "package_digest")) ||
                        !installed.descriptor.textEquals(PluginDescriptorText.Version, httpIntentText(entry, "version"))) {
                        return distributionError("distribution.package_changed") }
                    if (entry.field("enabled").getOrThrow().asBool()) { enabledNamespaces.add(namespace) }
                } finally { installed.close() }
            }
        }
        if (!firstAssembly.isEmpty()) {
            match (distributionRetryRegistryBusy<Unit>({ =>
                product.installFirstDistributionRegistryOnly(firstAssembly.toArray())
            })) {
                case PluginRegistryResult.Err(error) => try { return distributionError(error.code) } finally { error.close() }
                case PluginRegistryResult.Ok(_) => ()
            }
            // Release all preflight descriptors and cell payments BEFORE
            // launching bundled plugin processes so they do not overlap on
            // the 160 MiB DATA bank during startup handshakes.
            for (descriptor in descriptors) { descriptor.close() }
            descriptors.clear()
            for (payment in cellPayments) { payment.close() }
            cellPayments.clear()
            match (distributionRetryRegistryBusy<Unit>({ => product.activateFirstDistribution() })) {
                case PluginRegistryResult.Err(error) => try { return distributionError(error.code) } finally { error.close() }
                case PluginRegistryResult.Ok(_) => ()
            }
        }
        for (namespace in enabledNamespaces) {
            match (distributionRetryRegistryBusy<ProductPluginRecord>({ =>
                product.setPluginEnabled(namespace, true, PluginInstallScope.User)
            })) {
                case PluginRegistryResult.Err(error) => try { return distributionError(error.code) } finally { error.close() }
                case PluginRegistryResult.Ok(record) => record.close()
            }
        }
        match(workspaceDefault){case Some(value)=>
            match(seedDistributionWorkspace(product,value)){case Result.Err(error)=>return Result.Err(error);case Result.Ok(_)=>()}
            case None=>()}
        match (seedDistributionPolicies(product, policies, entries)) { case Result.Err(error) => return Result.Err(error); case Result.Ok(_) => () }
        match (readScopes) { case Some(value) =>
            match (seedDistributionReadScopes(product, value)) { case Result.Err(error) => return Result.Err(error); case Result.Ok(_) => () }
            case None => () }
        // Existing operator context is never replaced, including malformed
        // selections: the ordinary loader will retain its explicit diagnostic.
        if (template.isNone() || hasInitialContextConfiguration(product.settingsRoot)) { return Result.Ok(()) }
        let value = template.getOrThrow()
        let digest = match (distributionContentLock(product, selectedNamespace, httpIntentText(value, "package_digest"))) {
            case Some(text) => text
            case None =>
                if (product.hasDistributionDecision(selectedNamespace)) { return Result.Ok(()) }
                return distributionError("distribution.provider_missing") }
        // Bind the effective operator record, including a disabled or independently updated provider.
        value.put("package_digest", textValue(digest))
        let encoded = stringifyUnifiedJson(value)
        if (encoded.size > 65536) { return distributionError("distribution.context_invalid") }
        // Validate with current registry facts before publishing the file. This
        // does not read Skill content or produce a Run/Operation/approval.
        match (product.validateDistributionContext(encoded)) { case Result.Err(error) => return Result.Err(error); case Result.Ok(_) => () }
        let destination = Path(product.settingsRoot).join("plugins/context.json")
        let temporary = destination.toString() + ".distribution-" + ProductIds().nextInvocationId()
        try {
            File.writeTo(temporary, encoded.toArray())
            // Atomic no-replace publication preserves a concurrent explicit
            // operator choice. Imported plugins remain real registry records.
            try { rename(temporary, to: destination.toString(), overwrite: false) } catch (_: Exception) {
                if (!hasInitialContextConfiguration(product.settingsRoot)) { return distributionError("distribution.context_write_failed") }
            }
        } finally { if (exists(Path(temporary))) { remove(temporary) } }
        Result.Ok(())
    } catch (_: LogicalJsonPayloadError) { distributionError("extension.payload_capacity") }
    catch (_: Exception) { distributionError("distribution.invalid") }
    finally { for (descriptor in descriptors) { descriptor.close() } }
}

private func distributionRetryRegistryBusy<T>(action: () -> PluginRegistryResult<T>): PluginRegistryResult<T> {
    var attempt: Int64 = 0
    while (true) {
        let result = action()
        match (result) {
            case PluginRegistryResult.Err(error) =>
                if (error.code == "plugin.registry_busy" && attempt < 25) {
                    error.close()
                    attempt += 1
                    sleep(Duration.millisecond * 100)
                    continue
                }
                return PluginRegistryResult.Err(error)
            case PluginRegistryResult.Ok(value) => return PluginRegistryResult.Ok(value)
        }
    }
    action()
}

func distributionMember(root: String, relative: String, directory: Bool): String {
    if (!readViewRelativePath(relative)) { throw IllegalArgumentException("distribution member must be relative") }
    let path = Path(root).join(relative)
    // Every component is a real member, never a symlink trampoline.
    var current = Path(root)
    for (part in relative.split("/")) {
        current = current.join(part)
        if (FileInfo(current).isSymbolicLink()) { throw IllegalArgumentException("distribution member is symbolic") }
    }
    let info = FileInfo(path)
    if (canonicalize(path).toString() != path.toString() ||
        (directory && !info.isDirectory()) || (!directory && (!info.isRegular() || info.size > 65536))) {
        throw IllegalArgumentException("distribution member changed or exceeds its bound") }
    path.toString()
}
func distributionText(root: String, relative: String): String {
    let file = File(distributionMember(root, relative, false), OpenMode.Read)
    try {
        let bytes = ArrayList<Byte>(); let buffer = Array<Byte>(4096, repeat: 0)
        while (true) {
            let count = file.read(buffer)
            if (count == 0) { break }
            if (count > 65536 - bytes.size) { throw IllegalArgumentException("distribution text exceeds its bound") }
            for (index in 0..count) { bytes.add(buffer[index]) }
        }
        if (bytes.isEmpty()) { throw IllegalArgumentException("distribution text is empty") }
        String.fromUtf8(bytes.toArray())
    } finally { file.close() }
}
func distributionError<T>(code: String): Result<T> {
    Result.Err(AgentError(AgentErrorKind.Configuration, code, "bundled distribution defaults could not be applied; existing operator state was retained"))
}

func bindInitialContextRootTemplates(value: AgentValue, settings: String, workspace: String): Result<Unit> {
    let resources = value.field("resources") ?? nullValue()
    if (resources.unifiedKind != ValueKind.List || resources.items.size > 64) { return initialContextError("context.initial_configuration_invalid") }
    let settingsRoot = canonicalize(Path(settings)).toString(); let workspaceRoot = canonicalize(Path(workspace)).toString()
    for (resource in resources.items) {
        let source = httpIntentText(resource, "source")
        var root = ""; var suffix = ""
        if (source.startsWith("$" + "{settings_root}/")) { root = settingsRoot; suffix = source[17..] }
        else if (source.startsWith("$" + "{workspace_root}/")) { root = workspaceRoot; suffix = source[18..] }
        else if (source.contains("$") || !readViewAbsolutePath(source)) { return initialContextError("context.initial_root_template_invalid") }
        if (root != "") {
            if (!readViewRelativePath(suffix) || suffix.contains("$")) { return initialContextError("context.initial_root_template_invalid") }
            resource.put("source", textValue(Path(root).join(suffix).toString()))
        }
    }
    Result.Ok(())
}

private func seedDistributionPolicies(product: ProductRuntime, policies: AgentValue, entries: AgentValue): Result<Unit> {
    let destination = Path(product.settingsRoot).join("plugins/policies.json")
    // The entire operator file wins, including an explicitly absent binding.
    if (policies.fields.isEmpty() || exists(destination)) { return Result.Ok(()) }
    let bindings = ArrayList<ValueField>()
    for (policy in policies.fields) {
        let namespace = httpIntentText(policy.value, "namespace")
        var bundledDigest = ""
        for (entry in entries.items where httpIntentText(entry, "namespace") == namespace) {
            bundledDigest = httpIntentText(entry, "package_digest"); break
        }
        let digest = match (distributionContentLock(product, namespace, bundledDigest)) {
            case Some(text) => text
            case None =>
                if (product.hasDistributionDecision(namespace)) { continue }
                return distributionError("distribution.policy_missing") }
        let fields=ArrayList<ValueField>([ValueField("namespace", textValue(namespace)),
            ValueField("provider", textValue(httpIntentText(policy.value, "provider"))), ValueField("package_digest", textValue(digest))])
        if(policy.name=="workflow" && policy.value.field("plan_tool").isSome()){
            fields.add(ValueField("plan_tool",textValue(httpIntentText(policy.value,"plan_tool"))))}
        bindings.add(ValueField(policy.name,objectValue(fields.toArray())))
    }
    let encoded = stringifyUnifiedJson(objectValue([ValueField("version", integerValue(1)), ValueField("bindings", objectValue(bindings.toArray()))]))
    if (encoded.size > 65536) { return distributionError("distribution.policy_invalid") }
    let temporary = destination.toString() + ".distribution-" + ProductIds().nextInvocationId()
    try {
        File.writeTo(temporary, encoded.toArray())
        try { rename(temporary, to: destination.toString(), overwrite: false) }
        catch (_: Exception) { if (!exists(destination)) { return distributionError("distribution.policy_write_failed") } }
    } finally { if (exists(Path(temporary))) { remove(temporary) } }
    Result.Ok(())
}

// Portable operator data only. The Context reader still normalizes the actual
// roots, excludes credentials/state, and applies current capabilities/approval.
func distributionReadScopesValid(value: AgentValue): Bool {
    if (!httpIntentExactFields(value, ["version", "roots"]) || value.field("version").getOrThrow().unifiedKind != ValueKind.Number ||
        value.field("version").getOrThrow().asNumberText() != "1" || value.field("roots").getOrThrow().unifiedKind != ValueKind.List ||
        value.field("roots").getOrThrow().items.size > 64) { return false }
    let seen = HashSet<String>()
    for (root in value.field("roots").getOrThrow().items) {
        if (root.unifiedKind != ValueKind.Text || !root.text.startsWith("$" + "{settings_root}/") || root.text.size > 4096 || seen.contains(root.text)) { return false }
        let suffix = root.text[17..]
        if (!readViewRelativePath(suffix) || suffix.contains("$") || suffix.split("/")[0] == "plugins" || sensitiveReadPath("/" + suffix)) { return false }
        for (part in suffix.split("/") where [".git", ".hg", ".svn", ".ssh", ".gnupg", ".aws", ".kube"].contains(part.toAsciiLower())) { return false }
        seen.add(root.text)
    }
    true
}
func seedDistributionReadScopes(product: ProductRuntime, value: AgentValue): Result<Unit> {
    let destination = Path(product.settingsRoot).join("plugins/read-scopes.json")
    // Even an invalid operator file is an explicit choice, never overwritten.
    if (exists(destination)) { return Result.Ok(()) }
    if (!exists(destination.parent)) { Directory.create(destination.parent, recursive: true) }
    let encoded = stringifyUnifiedJson(value)
    if (encoded.size > 65536) { return distributionError("distribution.read_scopes_invalid") }
    let temporary = destination.toString() + ".distribution-" + ProductIds().nextInvocationId()
    try {
        File.writeTo(temporary, encoded.toArray())
        try { rename(temporary, to: destination.toString(), overwrite: false) }
        catch (_: Exception) { if (!exists(destination)) { return distributionError("distribution.read_scopes_write_failed") } }
    } finally { if (exists(Path(temporary))) { remove(temporary) } }
    Result.Ok(())
}

// Selection is data only. Existing operator choices, including disabled or
// malformed choices, win. IO still needs the actual selected Root and approval.
func seedDistributionWorkspace(product: ProductRuntime, value: AgentValue): Result<Unit> {
    let destination=Path(product.settingsRoot).join("plugins/workspace-tools.json")
    if(exists(destination)){return Result.Ok(())}
    let namespace = httpIntentText(value, "namespace")
    let digest = match (distributionContentLock(product, namespace, httpIntentText(value, "package_digest"))) {
        case Some(text) => text
        case None =>
            if (product.hasDistributionDecision(namespace)) { return Result.Ok(()) }
            return distributionError("distribution.workspace_missing") }
    let encoded=stringifyUnifiedJson(objectValue([ValueField("schema",textValue("axyndra.workspace-tools/v1")),
        ValueField("namespace",textValue(namespace)), ValueField("package_digest",textValue(digest))]))
    if(encoded.size>16384){return distributionError("distribution.workspace_invalid")}
    if(!exists(destination.parent)){Directory.create(destination.parent,recursive:true)}
    let temporary=destination.toString()+".distribution-"+ProductIds().nextInvocationId()
    try{
        File.writeTo(temporary,encoded.toArray())
        try{rename(temporary,to:destination.toString(),overwrite:false)}
        catch(_:Exception){if(!exists(destination)){return distributionError("distribution.workspace_write_failed")}}
    }finally{if(exists(Path(temporary))){remove(temporary)}}
    Result.Ok(())
}

// Select against a fresh snapshot at each original lookup. Only a content lock leaves;
// if it equals the already bound manifest text, not even a Registry text copy is needed.
private func distributionContentLock(product: ProductRuntime, namespace: String, bundledDigest: String): ?String {
    let records = product.pluginSnapshots()
    try {
        var best: Int64 = -1
        var rank: Int64 = -1
        for (index in 0..records.size) {
            let record = records.at(index)
            if (record.descriptor.textEquals(PluginDescriptorText.Namespace, namespace)) {
                let candidate = distributionPluginScopeRank(record)
                if (candidate > rank) { rank = candidate; best = index }
            }
        }
        if (best < 0) { return None<String> }
        let selected = records.at(best)
        if (selected.textEquals(PluginRecordText.ContentLock, bundledDigest)) { return Some(bundledDigest) }
        Some(productRegistryCopyText83(selected.copyText(PluginRecordText.ContentLock)))
    } finally { records.close() }
}

private func distributionPluginScopeRank(record: ProductPluginRecord): Int64 {
    if (pluginScopeEquals(record.scope, PluginInstallScope.User) && record.explicitlyDisabled) { return 2 }
    if (pluginScopeEquals(record.scope, PluginInstallScope.Workspace)) { return 1 }
    0
}
