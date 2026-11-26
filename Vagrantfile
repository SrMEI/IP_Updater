Vagrant.configure("2") do |config|
  config.vm.box = "bento/debian-13"
  config.vm.hostname = "lab-ip-updater"
  config.vm.network "forwarded_port", guest: 80, host: 8080, host_ip: "127.0.0.1"
  config.vm.provider "virtualbox" do |vb|
    vb.name = "lab-ip-updater-v17"
    vb.memory = 4096
    vb.cpus = 2
  end
  config.vm.provision "shell", path: "provision.sh"
end
