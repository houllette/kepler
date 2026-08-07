# Kepler starts its own tree when the application boots. Tests need to install
# their own watches into the same named processes, so the application-started
# tree is stopped here and each test starts a supervised one of its own.
Application.stop(:kepler)

ExUnit.start()
