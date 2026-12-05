import SwiftUI
import GatewayControl
import GatewayCore

@MainActor struct GatewayInstances:View {
    let snapshot:ControlSnapshot
    let send:(ControlRequest) async->ControlReply
    @State private var selected:String?
    @State private var name=""
    @State private var base=""
    @State private var key=""
    @State private var draft=""
    @State private var original=""
    @State private var tag=""
    @State private var message=""
    @State private var busy=false
    @State private var adding=false
    @State private var reviewing=false
    private var current:ManagedInstance? {snapshot.instances.first{$0.id==selected}}
    var body:some View {
        Group {
            Section("Managed instances") {
                ForEach(snapshot.instances){i in
                    Button{selected=i.id;draft="";original="";tag="";message=""}label:{VStack(alignment:.leading){Text(i.name);Text(i.base).font(.caption).foregroundStyle(.secondary)}}
                        .disabled(busy || draft != original)
                }
                Button("Connect to an Instance…"){adding.toggle()}.disabled(!snapshot.configured || busy || draft != original)
            }
            if adding {
                Section("Existing CPA instance") {
                    TextField("Name",text:$name)
                    TextField("Base URL",text:$base,prompt:Text("https://models.example.com/team"))
                    SecureField("Management key",text:$key)
                    Button("Verify and Connect"){connect()}.disabled(name.isEmpty || base.isEmpty || key.isEmpty || busy)
                }
            }
            if let i=current {
                Section {
                    LabeledContent("Destination",value:i.base)
                    Button(tag.isEmpty ? "Read Configuration":"Read Latest and Keep Draft"){fetch(i)}.disabled(busy)
                    if !tag.isEmpty {
                        TextEditor(text:$draft).font(.system(.body,design:.monospaced)).frame(minHeight:135).accessibilityLabel("Remote YAML configuration")
                        HStack{Button("Discard Draft"){draft=original}.disabled(draft==original);Spacer();Button("Review Changes…"){reviewing=true}.disabled(draft==original || busy)}
                    }
                } header:{Text(i.name)} footer:{Text("Changes apply only to this instance. The document can contain credentials.")}
            }
            if !message.isEmpty {Text(message).foregroundStyle(.secondary)}
        }.alert("Apply changes to "+(current?.name ?? "instance")+"?",isPresented:$reviewing){
            Button("Cancel",role:.cancel){};Button("Apply Changes"){if let i=current {save(i)}}
        } message:{
            let changes=draft.components(separatedBy:"\n").difference(from:original.components(separatedBy:"\n"))
            Text("\(changes.insertions.count) lines added; \(changes.removals.count) removed. Destination: "+(current?.base ?? ""))
        }
    }
    private func connect(){busy=true;Task{let r=await send(.init(.addInstance,revision:snapshot.revision,fields:["name":name,"base":base,"key":key]));message=r.error ?? r.message ?? "";if r.error==nil {key="";adding=false;selected=r.snapshot?.instances.last?.id};busy=false}}
    private func fetch(_ i:ManagedInstance){busy=true;Task{let edited=draft != original;let r=await send(.init(.readInstance,fields:["id":i.id]));if let value=r.value,let etag=r.etag {original=value;tag=etag;if !edited {draft=value};message=edited ? "Your draft is retained. Review it against the current version before applying.":"Configuration received."}else{message=r.error ?? "Could not read the instance."};busy=false}}
    private func save(_ i:ManagedInstance){busy=true;Task{let r=await send(.init(.saveInstance,revision:snapshot.revision,fields:["id":i.id,"draft":draft,"etag":tag]));if let value=r.value,let etag=r.etag {draft=value;original=value;tag=etag};message=r.error.map{$0+" Your draft is retained."} ?? "Configuration saved.";busy=false}}
}
